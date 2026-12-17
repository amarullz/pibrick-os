FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive
ENV TZ=Etc/UTC

RUN apt-get update && apt-get install -y --no-install-recommends \
    bash \
    ca-certificates \
    coreutils \
    curl \
    dosfstools \
    e2fsprogs \
    fdisk \
    file \
    git \
    kmod \
    less \
    mount \
    parted \
    python3 \
    qemu-user-static \
    binfmt-support \
    rsync \
    squashfs-tools \
    sudo \
    systemd \
    systemd-container \
    udev \
    util-linux \
    xz-utils \
    zstd \
    && rm -rf /var/lib/apt/lists/*

# The build container runs privileged so it can attach loop devices and mount
# the image. binfmt_misc registration is attempted at runtime by build-image.sh.
WORKDIR /workspace
