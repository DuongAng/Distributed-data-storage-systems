#!/bin/bash
# ETAP 1: Streaming Replication setup

set -e

#  Create 2 containers 
lxc launch ubuntu:24.04 pg-primary
lxc launch ubuntu:24.04 pg-standby
sleep 10

#  Install PostgreSQL on both 
lxc exec pg-primary -- apt update
lxc exec pg-primary -- apt install -y postgresql
lxc exec pg-standby -- apt update
lxc exec pg-standby -- apt install -y postgresql

#  Configure primary 
lxc exec pg-primary -- bash <<'INNER'
cat >> /etc/postgresql/16/main/postgresql.conf <<CONF
listen_addresses = '*'
wal_level = replica
max_wal_senders = 10
max_replication_slots = 10
wal_log_hints = on
hot_standby = on
CONF

cat >> /etc/postgresql/16/main/pg_hba.conf <<HBA
host replication replicator 10.193.241.0/24 scram-sha-256
host all         all        10.193.241.0/24 scram-sha-256
host all         all        192.168.233.0/24 scram-sha-256
HBA

systemctl restart postgresql
INNER

#  Create users 
lxc exec pg-primary -- sudo -u postgres psql <<'SQL'
CREATE ROLE replicator WITH REPLICATION LOGIN PASSWORD 'replpass123';
CREATE ROLE labuser    WITH LOGIN              PASSWORD 'labpass123';
SQL

#  Create database + tables 
lxc exec pg-primary -- sudo -u postgres psql <<'SQL'
CREATE DATABASE labdb OWNER labuser;
\c labdb
GRANT ALL ON SCHEMA public TO labuser;

CREATE TABLE products (
    id    SERIAL PRIMARY KEY,
    name  VARCHAR(100),
    price NUMERIC(10,2)
);

CREATE TABLE orders (
    id         SERIAL PRIMARY KEY,
    product_id INTEGER REFERENCES products(id),
    quantity   INTEGER
);

GRANT ALL ON products, orders TO labuser;
GRANT ALL ON SEQUENCE products_id_seq, orders_id_seq TO labuser;

INSERT INTO products (name, price) VALUES ('Coffee', 4.50), ('Tea', 3.00);
INSERT INTO orders (product_id, quantity) VALUES (1, 2);
SQL

#  Clone standby from primary 
lxc exec pg-standby -- systemctl stop postgresql
lxc exec pg-standby -- rm -rf /var/lib/postgresql/16/main
lxc exec pg-standby -- sudo -u postgres bash -c "
PGPASSWORD=replpass123 pg_basebackup \
    -h 10.193.241.226 \
    -U replicator \
    -D /var/lib/postgresql/16/main \
    -R \
    -S standby_slot_1 \
    -C \
    -P
"
lxc exec pg-standby -- chown -R postgres:postgres /var/lib/postgresql/16/main
lxc exec pg-standby -- chmod 0700 /var/lib/postgresql/16/main
lxc exec pg-standby -- systemctl start postgresql

#  Verify replication 
sleep 5
lxc exec pg-primary -- sudo -u postgres psql -c \
  "SELECT application_name, state, sent_lsn, replay_lsn FROM pg_stat_replication;"
lxc exec pg-standby -- sudo -u postgres psql -c "SELECT pg_is_in_recovery();"

#  Snapshot 
lxc snapshot pg-primary etap1-done
lxc snapshot pg-standby etap1-done

