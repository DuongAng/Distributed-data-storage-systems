#!/bin/bash
# ETAP 3: Recovery via pg_rewind + role restoration

set -e

#  Clean up garbage on old primary 
lxc exec pg-primary -- rm /mnt/pgdata-primary/garbage.bin
lxc exec pg-primary -- df -h /mnt/pgdata-primary

#  Grant 4 functions to replicator on new master (standby) 
lxc exec pg-standby -- sudo -u postgres psql <<'SQL'
GRANT EXECUTE ON FUNCTION pg_ls_dir(text)                                TO replicator;
GRANT EXECUTE ON FUNCTION pg_stat_file(text)                             TO replicator;
GRANT EXECUTE ON FUNCTION pg_read_binary_file(text)                      TO replicator;
GRANT EXECUTE ON FUNCTION pg_read_binary_file(text,bigint,bigint,boolean) TO replicator;
SQL

#  pg_rewind #1: old primary <- new master 
lxc exec pg-primary -- sudo -u postgres /usr/lib/postgresql/16/bin/pg_rewind \
    --target-pgdata=/mnt/pgdata-primary/pgdata \
    --source-server="host=10.193.241.121 user=replicator password=replpass123 dbname=postgres" \
    --progress
# Output: servers diverged at 0/3439A70, copied 52 MB, Done

#  Configure old primary as replica 
lxc exec pg-primary -- sudo -u postgres touch /mnt/pgdata-primary/pgdata/standby.signal
lxc exec pg-primary -- bash -c "cat > /mnt/pgdata-primary/pgdata/postgresql.auto.conf <<CONF
primary_conninfo = 'host=10.193.241.121 user=replicator password=replpass123'
primary_slot_name = 'primary_slot_1'
CONF"
lxc exec pg-primary -- chown postgres:postgres /mnt/pgdata-primary/pgdata/postgresql.auto.conf

#  Create new slot on new master 
lxc exec pg-standby -- sudo -u postgres psql -c \
    "SELECT pg_create_physical_replication_slot('primary_slot_1');"

#  Start old primary as replica 
lxc exec pg-primary -- systemctl start postgresql
sleep 5
lxc exec pg-primary -- sudo -u postgres psql -c "SELECT pg_is_in_recovery();"

#  Enable wal_log_hints on old standby (was missing - pg_basebackup didn't copy config) 
lxc exec pg-standby -- bash <<'INNER'
grep -q '^wal_log_hints' /etc/postgresql/16/main/postgresql.conf \
    || echo 'wal_log_hints = on' >> /etc/postgresql/16/main/postgresql.conf
systemctl restart postgresql
INNER
sleep 3
lxc exec pg-standby -- sudo -u postgres psql -c "CHECKPOINT;"

#  Role swap: stop new master, wait old primary catchup, promote 
lxc exec pg-standby -- systemctl stop postgresql
sleep 5
lxc exec pg-primary -- sudo -u postgres psql -c "SELECT pg_last_wal_replay_lsn();"
lxc exec pg-primary -- sudo -u postgres psql -c "SELECT pg_promote();"
# Timeline goes 2 -> 3

#  Clean shutdown of old standby (required for pg_rewind target) 
lxc exec pg-standby -- systemctl start postgresql
sleep 3
lxc exec pg-standby -- sudo -u postgres psql -c "CHECKPOINT;"
lxc exec pg-standby -- systemctl stop postgresql

#  Grant 4 functions to replicator on old primary (now master again) 
lxc exec pg-primary -- sudo -u postgres psql <<'SQL'
GRANT EXECUTE ON FUNCTION pg_ls_dir(text)                                TO replicator;
GRANT EXECUTE ON FUNCTION pg_stat_file(text)                             TO replicator;
GRANT EXECUTE ON FUNCTION pg_read_binary_file(text)                      TO replicator;
GRANT EXECUTE ON FUNCTION pg_read_binary_file(text,bigint,bigint,boolean) TO replicator;
SQL

#  pg_rewind #2: old standby <- old primary 
lxc exec pg-standby -- sudo -u postgres /usr/lib/postgresql/16/bin/pg_rewind \
    --target-pgdata=/var/lib/postgresql/16/main \
    --source-server="host=10.193.241.226 user=replicator password=replpass123 dbname=postgres" \
    --progress
# Output: servers diverged at 0/3448BC8, copied 68 MB, Done

#  Configure old standby as replica of old primary (Etap 1 config restored) 
lxc exec pg-standby -- sudo -u postgres touch /var/lib/postgresql/16/main/standby.signal
lxc exec pg-standby -- bash -c "cat > /var/lib/postgresql/16/main/postgresql.auto.conf <<CONF
primary_conninfo = 'host=10.193.241.226 user=replicator password=replpass123'
primary_slot_name = 'standby_slot_1'
CONF"
lxc exec pg-standby -- chown postgres:postgres /var/lib/postgresql/16/main/postgresql.auto.conf

#  Recreate slot on old primary 
lxc exec pg-primary -- sudo -u postgres psql -c \
    "SELECT pg_create_physical_replication_slot('standby_slot_1');"

#  Start old standby as replica 
lxc exec pg-standby -- systemctl start postgresql
sleep 5

#  Verify final state
lxc exec pg-primary -- sudo -u postgres psql -c "SELECT pg_is_in_recovery();"  # f
lxc exec pg-standby -- sudo -u postgres psql -c "SELECT pg_is_in_recovery();"  # t
lxc exec pg-primary -- sudo -u postgres psql -c \
    "SELECT application_name, state, sent_lsn, replay_lsn FROM pg_stat_replication;"

#  Final demo 
PGPASSWORD=labpass123 psql -h 10.193.241.226 -U labuser -d labdb -c \
    "INSERT INTO products (name, price) VALUES ('final demo after full recovery', 1.00) RETURNING id;"
PGPASSWORD=labpass123 psql -h 10.193.241.121 -U labuser -d labdb -c \
    "SELECT * FROM products WHERE name='final demo after full recovery';"

# Standby read-only check
PGPASSWORD=labpass123 psql -h 10.193.241.121 -U labuser -d labdb -c \
    "INSERT INTO products (name, price) VALUES ('x', 1);" || echo "Standby read-only: OK"

#  Snapshot

lxc snapshot pg-primary etap3-done
lxc snapshot pg-standby etap3-done
