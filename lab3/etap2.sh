#!/bin/bash
# ETAP 2: Disk Full + Failover

set -e

#  Create 2GB loop device on host 
sudo mkdir -p /opt/pgdisk
sudo fallocate -l 2G /opt/pgdisk/pgdata-primary.img
sudo mkfs.ext4 /opt/pgdisk/pgdata-primary.img
sudo losetup -fP /opt/pgdisk/pgdata-primary.img

#  Passthrough into pg-primary 
lxc config set pg-primary security.privileged=true
lxc config device add pg-primary pgloop unix-block source=/dev/loop0
lxc restart pg-primary
sleep 5

#  Mount + migrate PGDATA 
lxc exec pg-primary -- bash <<'INNER'
mkdir -p /mnt/pgdata-primary
mount /dev/loop0 /mnt/pgdata-primary
systemctl stop postgresql
rsync -a /var/lib/postgresql/16/main/ /mnt/pgdata-primary/pgdata/
chown -R postgres:postgres /mnt/pgdata-primary/pgdata
chmod 0700 /mnt/pgdata-primary/pgdata
sed -i "s|^#*data_directory.*|data_directory = '/mnt/pgdata-primary/pgdata'|" \
    /etc/postgresql/16/main/postgresql.conf
systemctl start postgresql
INNER

#  Pre-incident writes (2 sessions, 2 transactions) 
PGPASSWORD=labpass123 psql -h 10.193.241.226 -U labuser -d labdb -c \
    "INSERT INTO products (name, price) VALUES ('Pre-incident B', 99.99);"
PGPASSWORD=labpass123 psql -h 10.193.241.226 -U labuser -d labdb -c \
    "INSERT INTO orders (product_id, quantity) VALUES (3, 7);"

#  Fill disk to trigger PANIC 
lxc exec pg-primary -- bash -c "dd if=/dev/zero of=/mnt/pgdata-primary/garbage.bin bs=1M" || true
# Result: "No space left on device", PostgreSQL PANIC: could not write checkpoint

#  Save crash log as evidence 
lxc exec pg-primary -- cp /var/log/postgresql/postgresql-16-main.log /tmp/etap2-crash-log.txt
lxc file pull pg-primary/tmp/etap2-crash-log.txt /mnt/c/Users/admin/Desktop/lab3-etap2-crash-log.txt

#  Stop crashed Postgres 
lxc exec pg-primary -- systemctl stop postgresql

#  Failover: promote standby 
lxc exec pg-standby -- sudo -u postgres psql -c "SELECT pg_promote();"
sleep 3
lxc exec pg-standby -- sudo -u postgres psql -c "SELECT pg_is_in_recovery();"

#  Fix standby config (pg_basebackup didn't copy /etc/postgresql/) 
lxc exec pg-standby -- bash <<'INNER'
sed -i "s|^#*listen_addresses.*|listen_addresses = '*'|" \
    /etc/postgresql/16/main/postgresql.conf
cat >> /etc/postgresql/16/main/pg_hba.conf <<HBA
host all all 10.193.241.0/24  scram-sha-256
host all all 192.168.233.0/24 scram-sha-256
HBA
systemctl restart postgresql
INNER

#  Client writes to new master 
PGPASSWORD=labpass123 psql -h 10.193.241.121 -U labuser -d labdb -c \
    "INSERT INTO orders (product_id, quantity) VALUES (39, 50) RETURNING id;"
PGPASSWORD=labpass123 psql -h 10.193.241.121 -U labuser -d labdb -c \
    "UPDATE products SET price = 999.99 WHERE id = 39;"

#  Snapshot 
lxc snapshot pg-primary etap2-done
lxc snapshot pg-standby etap2-done

