# Debian provides a modern live-build (xorriso-based, with proper UEFI +
# Secure Boot support). Ubuntu's archive still ships the ancient live-build
# 3.0~a57 fork, which cannot produce a bootable grub-efi image — so we build
# the Ubuntu-based ISO from a Debian host instead.
#
# ubuntu-keyring (packaged in Debian) provides
# /usr/share/keyrings/ubuntu-archive-keyring.gpg, which debootstrap needs to
# verify the noble Release file. We used to scrape archive.ubuntu.com's pool
# directory listing for it, but that listing now returns 403 to CI runners.
FROM --platform=linux/amd64 debian:trixie-slim

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
    live-build \
    debootstrap \
    ca-certificates \
    curl \
    wget \
    gnupg \
    gpgv \
    xorriso \
    squashfs-tools \
    grub-efi-amd64-bin \
    grub-pc-bin \
    grub-common \
    mtools \
    dosfstools \
    cpio \
    rsync \
    ubuntu-keyring \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /build

CMD ["./scripts/build.sh"]
