ARG BUSYBOX_VERSION=1.37.0
ARG RUNC_VERSION=v1.4.2
ARG E2FSPROGS_VERSION=1.47.2
# The kernel: a kernel.org release tarball (checked against its sha256),
# with the patches in assets/patches/linux applied in order. LOCALVERSION
# is appended to the release (uname -r), e.g. "-vibeduo.1" -> 7.3.0-vibeduo.1.
ARG LINUX_VERSION=7.3
ARG LINUX_SHA256=87363c24f10e06321eb362765521094e94471f6bff8bce2d6b3e40f39f004953
ARG LINUX_LOCALVERSION=

ARG LINUX_LOGLEVEL=7
ARG INIT_DEBUG=true
ARG VM_MEMORY_SIZE_MB=320
# Extra config entries (e.g. 'drive1: { file: "home.img" },'), one per line.
ARG VM_CONFIG_EXTRA=
ARG NO_VMTOUCH=
ARG NO_BINFMT=
ARG EXTERNAL_BUNDLE=
# true: the init ISO ships no runc; init runs the command directly (pivot_root
# with the spec's mounts) on every boot.
ARG NO_RUNC=

FROM scratch AS oci-image-src
COPY . .

FROM golang:1.26-trixie AS bundle-dev
ARG TARGETPLATFORM
ARG INIT_DEBUG
ARG NO_VMTOUCH
ARG NO_BINFMT
ARG EXTERNAL_BUNDLE
ARG NO_RUNC
COPY --link --from=assets / /work
WORKDIR /work
RUN go build -o /bin/create-spec ./cmd/create-spec
COPY --link --from=oci-image-src / /oci
RUN mkdir -p /out/oci/rootfs /out/oci/bundle && \
    NO_VMTOUCH_F=false && \
    NO_BINFMT_F=false && \
    if test "${NO_VMTOUCH}" != "" ; then NO_VMTOUCH_F="${NO_VMTOUCH}" ; fi && \
    if test "${NO_BINFMT}" != "" ; then NO_BINFMT_F="${NO_BINFMT}" ; fi && \
    EXTERNAL_BUNDLE_F=false && \
    if test "${EXTERNAL_BUNDLE}" = "true" ; then EXTERNAL_BUNDLE_F=true ; fi && \
    NO_RUNC_F=false && \
    if test "${NO_RUNC}" = "true" ; then NO_RUNC_F=true ; fi && \
    create-spec --debug=${INIT_DEBUG} --debug-init=false --no-vmtouch=${NO_VMTOUCH_F} --external-bundle=${EXTERNAL_BUNDLE_F} --no-binfmt=${NO_BINFMT_F} --no-runc=${NO_RUNC_F} \
    --image-config-path=/oci/image.json \
    --runtime-config-path=/oci/spec.json \
    --rootfs-path=/oci/rootfs \
    /oci "${TARGETPLATFORM}" /out/oci/rootfs
RUN if test -f image.json; then mv image.json /out/oci/ ; fi && \
    if test -f spec.json; then mv spec.json /out/oci/ ; fi
RUN mv initconfig.json /out/oci/

FROM ubuntu:26.04 AS gcc-aarch64-linux-gnu-base
# On an arm64 build host the native toolchain already answers to the
# aarch64-linux-gnu- prefix; elsewhere install the cross toolchain.
RUN apt-get update && \
    if [ "$(dpkg --print-architecture)" = arm64 ]; then \
        apt-get install -y gcc libc6-dev linux-libc-dev git make; \
    else \
        apt-get install -y gcc-aarch64-linux-gnu libc-dev-arm64-cross linux-libc-dev-arm64-cross git make; \
    fi

FROM gcc-aarch64-linux-gnu-base AS linux-aarch64-dev-common
ARG LINUX_VERSION
ARG LINUX_SHA256
RUN apt-get update && apt-get install -y gperf flex bison bc libelf-dev curl xz-utils patch
RUN mkdir /work-buildlinux
WORKDIR /work-buildlinux
RUN curl -fsSL "https://cdn.kernel.org/pub/linux/kernel/v${LINUX_VERSION%%.*}.x/linux-${LINUX_VERSION}.tar.xz" -o linux.tar.xz && \
    echo "${LINUX_SHA256}  linux.tar.xz" | sha256sum -c - && \
    tar -xJf linux.tar.xz && mv "linux-${LINUX_VERSION}" linux && rm linux.tar.xz

FROM linux-aarch64-dev-common AS linux-aarch64-dev
ARG LINUX_LOCALVERSION
WORKDIR /work-buildlinux/linux
COPY --link --from=assets /patches/linux /patches/linux
RUN for p in /patches/linux/*.patch; do patch -p1 --forward < "$p"; done && \
    grep -qE '^#define HVC_ALLOC_TTY_ADAPTERS[[:space:]]+16$' drivers/tty/hvc/hvc_console.h && \
    grep -qE '^#define MAX_NR_HVC_CONSOLES[[:space:]]+16$' drivers/tty/hvc/hvc_console.h
COPY --link --from=assets /config/tinyarm/linux_arm64_config ./.config
RUN scripts/config --set-str LOCALVERSION "${LINUX_LOCALVERSION}" --disable LOCALVERSION_AUTO && \
    make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- olddefconfig && \
    make -s ARCH=arm64 kernelrelease && \
    make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- -j$(nproc) Image && \
    mkdir /out && \
    mv /work-buildlinux/linux/arch/arm64/boot/Image /out/bzImage && \
    cp /work-buildlinux/linux/System.map /out/System.map && \
    make clean

FROM golang:1.26-trixie AS init-aarch64-dev
COPY --link --from=assets / /work
WORKDIR /work
ENV GOCACHE=/tmp/gocache GOMODCACHE=/tmp/gomod
ARG INIT_CACHEBUST=0
RUN echo "init cachebust ${INIT_CACHEBUST}" >/dev/null
RUN GOARCH=arm64 go build -ldflags "-s -w -extldflags '-static'" -tags "osusergo netgo static_build" -o /out/init ./cmd/init

# With NO_RUNC=true the stage leaves /out empty and the ISO has no runc.
FROM golang:1.26-trixie AS runc-aarch64-dev
ARG RUNC_VERSION
ARG NO_RUNC
# Not under /tmp: a --link copy there would leave /tmp unwritable for apt.
COPY --link --from=assets /patches/runc-tinyarm-device-rules.patch /patches/runc-tinyarm-device-rules.patch
RUN mkdir -p /out && \
    if test "${NO_RUNC}" != "true" ; then \
        apt-get update -y && \
        if [ "$(dpkg --print-architecture)" = arm64 ]; then \
            apt-get install -y gcc libc6-dev git make gperf; \
        else \
            apt-get install -y gcc-aarch64-linux-gnu libc-dev-arm64-cross git make gperf; \
        fi && \
        git clone https://github.com/opencontainers/runc.git /go/src/github.com/opencontainers/runc && \
        cd /go/src/github.com/opencontainers/runc && \
        git checkout "${RUNC_VERSION}" && \
        git apply /patches/runc-tinyarm-device-rules.patch && \
        make static GOARCH=arm64 CC=aarch64-linux-gnu-gcc GO_BUILDMODE_STATIC= LDFLAGS_STATIC='-linkmode external -extldflags -static' EXTRA_LDFLAGS='-s -w' BUILDTAGS="" && \
        mv runc /out/runc ; \
    fi

# vmtouch preloads runc and init into the page cache at boot. Packs built
# with NO_VMTOUCH=true (create-images.sh's default) never run it, so the
# stage then leaves /out empty and the ISO does not ship it.
FROM gcc-aarch64-linux-gnu-base AS vmtouch-aarch64-dev
ARG NO_VMTOUCH
RUN mkdir /out && \
    if test "${NO_VMTOUCH}" != "true" ; then \
        git clone https://github.com/hoytech/vmtouch.git && \
        cd vmtouch && \
        CC="aarch64-linux-gnu-gcc -static" make && \
        mv vmtouch /out/ ; \
    fi

FROM gcc-aarch64-linux-gnu-base AS busybox-aarch64-dev
ARG BUSYBOX_VERSION
RUN apt-get update -y && apt-get install -y gcc libc6-dev bzip2 wget
WORKDIR /work
RUN wget https://busybox.net/downloads/busybox-${BUSYBOX_VERSION}.tar.bz2
RUN bzip2 -d busybox-${BUSYBOX_VERSION}.tar.bz2
RUN tar xvf busybox-${BUSYBOX_VERSION}.tar
WORKDIR /work/busybox-${BUSYBOX_VERSION}
RUN make CROSS_COMPILE=aarch64-linux-gnu- LDFLAGS=--static defconfig && \
    sed -i \
        -e 's/^CONFIG_SHA1_HWACCEL=y/# CONFIG_SHA1_HWACCEL is not set/' \
        -e 's/^CONFIG_SHA256_HWACCEL=y/# CONFIG_SHA256_HWACCEL is not set/' \
        -e 's/^CONFIG_TC=y/# CONFIG_TC is not set/' \
        -e 's/^CONFIG_FEATURE_TC_INGRESS=y/# CONFIG_FEATURE_TC_INGRESS is not set/' \
        .config
RUN make CROSS_COMPILE=aarch64-linux-gnu- LDFLAGS=--static -j$(nproc)
RUN mkdir -p /out/bin && mv busybox /out/bin/busybox
RUN make LDFLAGS=--static defconfig && \
    sed -i \
        -e 's/^CONFIG_SHA1_HWACCEL=y/# CONFIG_SHA1_HWACCEL is not set/' \
        -e 's/^CONFIG_SHA256_HWACCEL=y/# CONFIG_SHA256_HWACCEL is not set/' \
        -e 's/^CONFIG_TC=y/# CONFIG_TC is not set/' \
        -e 's/^CONFIG_FEATURE_TC_INGRESS=y/# CONFIG_FEATURE_TC_INGRESS is not set/' \
        .config
RUN make LDFLAGS=--static -j$(nproc)
RUN for i in $(./busybox --list) ; do ln -s busybox /out/bin/$i ; done
RUN mkdir -p /out/usr/share/udhcpc/ && cp ./examples/udhcp/simple.script /out/usr/share/udhcpc/default.script

# Static mke2fs/resize2fs: init formats a blank data disk (drive1) as ext4
# and grows the filesystem when the disk file grew.
FROM alpine:3.22 AS e2fsprogs-aarch64-dev
ARG E2FSPROGS_VERSION
RUN apk add --no-cache build-base linux-headers wget xz
WORKDIR /work
RUN wget -q https://mirrors.edge.kernel.org/pub/linux/kernel/people/tytso/e2fsprogs/v${E2FSPROGS_VERSION}/e2fsprogs-${E2FSPROGS_VERSION}.tar.xz && \
    tar xf e2fsprogs-${E2FSPROGS_VERSION}.tar.xz
WORKDIR /work/e2fsprogs-${E2FSPROGS_VERSION}
RUN ./configure --disable-nls --enable-libuuid --enable-libblkid --disable-fuse2fs --disable-fsck --disable-uuidd LDFLAGS=-static && \
    make -j$(nproc) libs && make -j$(nproc) -C misc mke2fs && make -j$(nproc) -C resize resize2fs && \
    strip misc/mke2fs resize/resize2fs && mkdir -p /out/sbin && cp misc/mke2fs resize/resize2fs /out/sbin/

FROM gcc-aarch64-linux-gnu-base AS tini-aarch64-dev
RUN apt-get update -y && apt-get install -y cmake
ENV CFLAGS="-DPR_SET_CHILD_SUBREAPER=36 -DPR_GET_CHILD_SUBREAPER=37"
WORKDIR /work
RUN git clone -b v0.19.0 https://github.com/krallin/tini
WORKDIR /work/tini
ENV CC="aarch64-linux-gnu-gcc -static"
RUN cmake -DCMAKE_POLICY_VERSION_MINIMUM=3.5 . && make && mkdir /out/ && mv tini /out/

FROM ubuntu:26.04 AS rootfs-aarch64-dev
ARG ROOTFS_CACHEBUST=0
RUN echo "rootfs cachebust ${ROOTFS_CACHEBUST}" >/dev/null
RUN apt-get update -y && apt-get install -y mkisofs
COPY --link --from=busybox-aarch64-dev /out/ /rootfs/
COPY --link --from=runc-aarch64-dev /out/ /rootfs/sbin/
COPY --link --from=bundle-dev /out/ /rootfs/
COPY --link --from=init-aarch64-dev /out/init /rootfs/sbin/init
COPY --link --from=vmtouch-aarch64-dev /out/ /rootfs/bin/
COPY --link --from=tini-aarch64-dev /out/tini /rootfs/sbin/tini
COPY --link --from=e2fsprogs-aarch64-dev /out/sbin/ /rootfs/sbin/
RUN mkdir -p /rootfs/proc /rootfs/sys /rootfs/mnt /rootfs/run /rootfs/tmp /rootfs/dev /rootfs/var /rootfs/etc && \
    mknod /rootfs/dev/null c 1 3 && chmod 666 /rootfs/dev/null
RUN mkdir /out/ && mkisofs -R -o /out/rootfs.bin /rootfs/

FROM ubuntu:26.04 AS tinyarm-config-dev
ARG LINUX_LOGLEVEL
ARG VM_MEMORY_SIZE_MB
ARG VM_CONFIG_EXTRA
RUN apt-get update && apt-get install -y gettext-base && mkdir /out
COPY --link --from=assets /config/tinyarm/tinyarm-aarch64.config.template /
RUN cat /tinyarm-aarch64.config.template | LOGLEVEL=$LINUX_LOGLEVEL MEMORY_SIZE=$VM_MEMORY_SIZE_MB CONFIG_EXTRA="$VM_CONFIG_EXTRA" envsubst > /out/tinyarm.config

FROM scratch AS vm-aarch64-dev
COPY --link --from=linux-aarch64-dev /out/bzImage /pack/bzImage
COPY --link --from=linux-aarch64-dev /out/System.map /pack/System.map
COPY --link --from=rootfs-aarch64-dev /out/rootfs.bin /pack/rootfs.bin
COPY --link --from=tinyarm-config-dev /out/tinyarm.config /pack/config
