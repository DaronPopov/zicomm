#!/bin/sh
set -eu
umask 077
out=$1
cd "$out"
for ca in trusted foreign; do
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
        -keyout "$ca.key" -out "$ca.pem" -days 2 -subj "/CN=Zicomm test $ca" \
        -addext 'basicConstraints=critical,CA:TRUE' -addext 'keyUsage=critical,keyCertSign' >/dev/null 2>&1
done
for role in server client foreign-client; do
    case "$role" in
        server) ca=trusted; name=server.test; usage=serverAuth ;;
        client) ca=trusted; name=client.test; usage=clientAuth ;;
        foreign-client) ca=foreign; name=client.test; usage=clientAuth ;;
    esac
    openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$role.key" \
        -out "$role.csr" -subj "/CN=$name" >/dev/null 2>&1
    printf 'subjectAltName=DNS:%s\nextendedKeyUsage=%s\nkeyUsage=digitalSignature\n' "$name" "$usage" > "$role.ext"
    openssl x509 -req -in "$role.csr" -CA "$ca.pem" -CAkey "$ca.key" -CAcreateserial \
        -out "$role.pem" -days 2 -extfile "$role.ext" >/dev/null 2>&1
done
