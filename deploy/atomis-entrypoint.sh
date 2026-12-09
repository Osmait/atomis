#!/bin/sh
# Container entrypoint: hand /data to the atomis user, then run as it.
#
# The server runs other people's code, so it never runs as root. Hosts like
# Railway mount volumes owned by root, though, which a non-root image cannot
# write; their documented workaround (RAILWAY_RUN_UID=0) would run the whole
# service, programs included, as root. Instead the image starts as root and
# only this script does anything with it: it takes ownership of what in
# /data is not already the atomis user's, then becomes that user for good.
set -eu

if [ "$(id -u)" = 0 ]; then
    mkdir -p /data
    # Only what is not ours yet gets a chown; `find` still visits every
    # inode of the volume on each start.
    # -h: a link in the volume is re-owned itself, never what it points at.
    find /data -xdev ! -user atomis -exec chown -h atomis:atomis {} +
    export HOME=/home/atomis USER=atomis LOGNAME=atomis
    # no-new-privs: nothing the server starts can gain privileges through a
    # setuid binary (su, mount…), Landlock or not.
    exec setpriv --reuid=atomis --regid=atomis --init-groups --inh-caps=-all \
        --no-new-privs atomis-server "$@"
fi

exec atomis-server "$@"
