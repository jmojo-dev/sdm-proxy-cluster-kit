# Ubuntu 22.04 that boots systemd, for the tests run by tests/run-systemd.sh (iproute2 gives the kit ss, as on real hosts).
FROM ubuntu:22.04
RUN apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
      systemd systemd-sysv iproute2 python3 curl unzip openssl ca-certificates passwd >/dev/null && apt-get clean
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
