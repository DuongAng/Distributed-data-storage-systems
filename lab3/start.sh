wsl -d lab3

lxc start pg-primary
lxc start pg-standby
sleep 10

sudo losetup -fP /opt/pgdisk/pgdata-primary.img
lxc exec pg-primary -- mount /dev/loop0 /mnt/pgdata-primary

lxc exec pg-primary -- systemctl start postgresql@16-main
lxc exec pg-standby -- systemctl start postgresql@16-main

lxc exec pg-primary -- sudo -u postgres psql -c "SELECT pg_is_in_recovery();"
lxc exec pg-standby -- sudo -u postgres psql -c "SELECT pg_is_in_recovery();"
lxc exec pg-primary -- sudo -u postgres psql -c "SELECT state, sent_lsn, replay_lsn FROM pg_stat_replication;"