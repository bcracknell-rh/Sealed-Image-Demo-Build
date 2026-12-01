# Containerfile — Sealed bootc host with composefs root
#
# Builds a RHEL 10 bootc image that boots with the composefs
# backend. A signed Unified Kernel Image (UKI) embeds the composefs
# (fs-verity) digest; Secure Boot verifies the UKI, which in turn verifies
# every file on the root filesystem via fs-verity.
#
# This follows the canonical bootc "build from scratch" pattern: the target
# rootfs is reconstructed with `bootc-base-imagectl build-rootfs` and copied
# FROM scratch.
#
# Network access is confined to three early stages (`target-base`, `boot-rpms`,
# and `tools`). Every stage that contributes to the sealed tree runs with
# `--network=none`, so nothing the network sees can perturb the composefs
# digest.
#
# `systemd-ukify` (appstream) is installed in the `tools` stage for UKI
# generation and is never inherited by the final image. `systemd-sbsign`
# (part of the base `systemd` package, v257+) is already present in the
# target rootfs and is used to sign both the bootloader and the UKI — no
# EPEL or CRB repositories are required anywhere in this build.
# `systemd-boot-unsigned` and `flightctl-agent` (with its runtime dependencies)
# are installed offline after the rootfs is reconstructed.
#
# Both the db private key and the db certificate are passed as build
# secrets.  The cert is public, but using a secret mount avoids SELinux
# label mismatches on bind-mounted host files and keeps the cert out of
# any image layer.
#
# NOTE: `build-rootfs` runs `rpm-ostree compose` under bwrap and therefore
# needs extra capabilities at build time. The Justfile `build` recipe passes
# `--cap-add=all --security-opt=label=type:container_runtime_t --device /dev/fuse`.
#
# Build (see the Justfile `build` recipe):
#   podman build \
#     --cap-add=all --security-opt=label=type:container_runtime_t --device /dev/fuse \
#     --secret id=secureboot_key,src=target/keys/sb-db.key \
#     --secret id=secureboot_cert,src=keys/db.crt \
#     -t localhost/sealed-host:latest .

ARG base=registry.redhat.io/rhel10/rhel-bootc:10.3
# Extra packages to install into the sealed rootfs (space-separated).
# Example: --build-arg extra_packages="cloud-init" for cloud images.
# flightctl-agent is installed separately: its scriptlets cannot run in compose.
ARG extra_packages="vim-enhanced tmux bash-completion cockpit"
# Kernel console argument(s) baked into the UKI.
# Override for different platforms, e.g. --build-arg console_kargs="console=ttyS0,115200"
ARG console_kargs="console=hvc0,115200"
FROM ${base} as base

# ---------------------------------------------------------------------------
# Stage: target-base — "from scratch" rootfs build
# ---------------------------------------------------------------------------
# See <https://docs.fedoraproject.org/en-US/bootc/building-from-scratch/>
# We presently MUST do this to drop out the /sysroot/ostree content and to avoid
# the "implicit mtime on parent dirs" https://github.com/containers/composefs-rs/issues/132
# issue.
#
# Pass each extra package with its own --install option.
FROM base AS target-base
ARG extra_packages

# Workaround for https://github.com/coreos/rpm-ostree/pull/5597 (libdnf only
# reads the first armor block from a key file). RHEL 10's
# RPM-GPG-KEY-redhat-release contains three blocks (RSA, Ed448, ML-DSA);
# split them into individual files so rpm-ostree can import all of them.
RUN python3 - <<'EOF'
import re, pathlib
gpgdir = pathlib.Path("/etc/pki/rpm-gpg")
key = gpgdir / "RPM-GPG-KEY-redhat-release"
blocks = re.findall(
    r"-----BEGIN PGP PUBLIC KEY BLOCK-----.*?-----END PGP PUBLIC KEY BLOCK-----",
    key.read_text(), re.DOTALL)
for i, block in enumerate(blocks):
    (gpgdir / f"RPM-GPG-KEY-redhat-release-{i}").write_text(block + "\n")
EOF

# Use an rpm-ostree cache directory to work around package installation permission errors. 
# If build gails, preserve the working files and print diagnostic information to Github actions log
RUN --mount=type=tmpfs,target=/run --mount=type=tmpfs,target=/tmp <<'EOF'
set -euo pipefail


# An explicit cache keeps working files outside the temporary repository.
mkdir -p /var/tmp/bootc-debug-cache

set -- --manifest=standard --cachedir=/var/tmp/bootc-debug-cache
for package in ${extra_packages:-}; do
    set -- "$@" --install "$package"
done

build_status=0
RPMOSTREE_PRESERVE_TMPDIR=on-fail \
  /usr/libexec/bootc-base-imagectl build-rootfs \
    "$@" \
    /target-rootfs \
  || build_status=$?

if [ "$build_status" -ne 0 ]; then
    echo '=== Account-file metadata in preserved compose trees ==='
    find /var/tmp/bootc-debug-cache \
      \( -name shadow -o -name gshadow \
         -o -name passwd -o -name group \) \
      -exec stat -c '%a %u:%g %F %n' {} \; \
      || true

    echo '=== Build tool versions ==='
    rpm -q rpm-ostree ostree shadow-utils bubblewrap || true
fi

exit "$build_status"
EOF

# End

# Original Containerfile contents
#RUN --mount=type=tmpfs,target=/run --mount=type=tmpfs,target=/tmp \
#    /usr/libexec/bootc-base-imagectl build-rootfs --manifest=standard \
#    ${extra_packages:+--install $extra_packages} /target-rootfs

# Multi packages fix by GPT
#RUN --mount=type=tmpfs,target=/run --mount=type=tmpfs,target=/tmp <<'EORUN'
#set -euo pipefail
#
#args=(--manifest=standard)
#
#for package in ${extra_packages:-}; do
#    args+=(--install "$package")
#done

#/usr/libexec/bootc-base-imagectl build-rootfs \
#    "${args[@]}" \
#    /target-rootfs
#EORUN


# ---------------------------------------------------------------------------
# Stage: boot-rpms — download packages for the offline DNF installation
# ---------------------------------------------------------------------------
# Resolve against the exact reconstructed package set used by base-rootfs.
# --downloadonly does not run flightctl-agent's /var-writing scriptlets in the
# rpm-ostree compose sandbox. They run later under native DNF with writable /var.
FROM scratch AS boot-rpms
COPY --from=target-base /target-rootfs/ /
RUN --mount=type=tmpfs,target=/run --mount=type=tmpfs,target=/tmp <<'EORUN'
set -xeuo pipefail
mkdir -p /rpms
dnf config-manager --set-enabled edge-manager-1.4-for-rhel-10-x86_64-rpms
dnf -y install --downloadonly --downloaddir=/rpms systemd-boot-unsigned flightctl-agent
dnf clean all
EORUN

# ---------------------------------------------------------------------------
# Stage: tools — signing toolbox (never inherited by the final image)
# ---------------------------------------------------------------------------
# systemd-ukify is only needed at build time to assemble and sign the UKI.
# It is installed here from the RHEL 10 appstream repo — no EPEL or CRB
# required. systemd-sbsign (part of systemd v257, already in the base image)
# is used for all PE signing and is available everywhere without extra repos.
FROM base AS tools
RUN --mount=type=tmpfs,target=/run --mount=type=tmpfs,target=/tmp \
    dnf -y install systemd-ukify && \
    dnf clean all

# ---------------------------------------------------------------------------
# Stage: base-rootfs — clean rootfs + offline bootloader and agent installation
# ---------------------------------------------------------------------------
# The boot-rpms stage is bind-mounted so nothing extra lands in the sealed
# tree. Signing tools are NOT installed here.
#
# NOTE: buildah <1.43 doesn't invalidate this RUN's layer cache when the
# bind-mounted `boot-rpms` stage changes (https://github.com/containers/buildah/issues/6609,
# fixed in #6845). If you edit the boot-rpms stage and see stale results,
# delete the cached base-rootfs layer or build with --no-cache.
FROM scratch AS base-rootfs
COPY --from=target-base /target-rootfs/ /
RUN --network=none \
    --mount=type=tmpfs,target=/run --mount=type=tmpfs,target=/tmp \
    --mount=type=bind,from=boot-rpms,source=/rpms,target=/run/rpms \
    --mount=type=bind,from=boot-rpms,source=/etc/pki/rpm-gpg,target=/run/keys <<EORUN
set -xeuo pipefail
# We will use systemd-boot, so remove bootupd and shim (not needed: we sign
# and boot the UKI directly with our own Secure Boot key, no shim chain).
rpm -e bootupd shim-x64
# Import the Red Hat signing keys up front: offline, dnf can't fetch them itself.
rpm --import /run/keys/RPM-GPG-KEY-redhat-*
# Keep the rootless application user's home in writable /var, without a mailbox.
# Precreating it also avoids useradd side effects in the agent's %post script.
useradd --system --add-subids-for-system --create-home --user-group \
    --home-dir /var/home/flightctl --shell /bin/bash --no-log-init flightctl
# Recreate the same account IDs if a deployment has locally modified /etc.
# --add-subids-for-system allocates IDs needed by rootless Podman.
printf 'g flightctl %s\nu flightctl %s:%s "Flight Control application user" /var/home/flightctl /bin/bash\n' \
    "$(id -g flightctl)" "$(id -u flightctl)" "$(id -g flightctl)" \
    > /usr/lib/sysusers.d/flightctl-sealed.conf
# localpkg_gpgcheck enforces signatures on the local rpms (dnf leaves it off).
dnf -y install --disablerepo='*' --setopt=localpkg_gpgcheck=1 /run/rpms/*.rpm
rpm -q flightctl-agent
dnf clean all
EORUN

# ---------------------------------------------------------------------------
# Stage: penultimate — local config + sign systemd-boot + scrub /var
# ---------------------------------------------------------------------------
# This stage produces the exact filesystem tree that will be sealed, EXCEPT for
# the /boot UKI which is added in the final stage from the sealer's digest.
#
# sbsign is invoked from the `tools` bind-mount rather than installed here,
# so the signing binary never becomes part of the sealed tree.
FROM base-rootfs AS penultimate

# Recreate the agent's mutable home and linger state after the /var scrub.
COPY --chmod=0644 files/flightctl-sealed.conf /usr/lib/tmpfiles.d/flightctl-sealed.conf


# Check if flightctl_config secret is populated. If it is then write it to /etc/flightctl/config.yaml
RUN --network=none \
    --mount=type=tmpfs,target=/run \
    --mount=type=tmpfs,target=/tmp \
    --mount=type=secret,id=flightctl_config,required=false <<'EOF'
set -euo pipefail

if [ -s /run/secrets/flightctl_config ]; then
    install -D -o root -g root -m 0600 \
        /run/secrets/flightctl_config \
        /etc/flightctl/config.yaml \
    echo "Flightctl certificate added."
else
    echo "No flightctl cert found."
fi
EOF

# composefs needs fs-verity, which on the root fs means ext4 here. Default to ext4
# at install time via a bootc install config drop-in.
RUN --network=none --mount=type=tmpfs,target=/run --mount=type=tmpfs,target=/tmp <<EORUN
set -xeuo pipefail
mkdir -p /usr/lib/bootc/install
cat > /usr/lib/bootc/install/00-ext4-default.toml <<'EOF'
[install.filesystem.root]
type = "ext4"
EOF
EORUN

#COPY test.txt /home/root/test.txt

# Add Nginx Quadlet to the immutable host image
#RUN --network=none --mount=type=tmpfs,target=/run --mount=type=tmpfs,target=/tmp mkdir -p /usr/share/containers/systemd
#COPY --chmod=0644 nginx-sealed-proof.container /usr/share/containers/systemd/nginx-sealed-proof.container

# Open 8080 port for nginx
#RUN --network=none \
#    --mount=type=tmpfs,target=/run \
#    --mount=type=tmpfs,target=/tmp <<'EORUN'
#set -euxo pipefail
#
#firewall-offline-cmd --zone=public --add-port=8080/tcp
#firewall-offline-cmd --check-config
#EORUN

# Configure service startup before sealing the filesystem.
RUN --network=none --mount=type=tmpfs,target=/run --mount=type=tmpfs,target=/tmp \
    systemctl --root=/ enable flightctl-agent.service cockpit.socket && \
    systemctl --root=/ mask bootc-fetch-apply-updates.timer

# Sign systemd-boot with our Secure Boot key so UEFI firmware will load it.
# MUST happen before the seal so the signed binary is part of the digest.
# systemd-sbsign is part of the base systemd package (v257+) so it is already
# present in the target rootfs — no bind-mounts or extra tools needed.
RUN --network=none --mount=type=tmpfs,target=/run --mount=type=tmpfs,target=/tmp \
    --mount=type=secret,id=secureboot_key \
    --mount=type=secret,id=secureboot_cert <<EORUN
set -xeuo pipefail
/usr/lib/systemd/systemd-sbsign sign \
    --private-key /run/secrets/secureboot_key \
    --certificate /run/secrets/secureboot_cert \
    --output /tmp/systemd-bootx64.efi.signed \
    /usr/lib/systemd/boot/efi/systemd-bootx64.efi
mv /tmp/systemd-bootx64.efi.signed /usr/lib/systemd/boot/efi/systemd-bootx64.efi
EORUN

# Scrub the dnf/rpm bookkeeping the post-copy install left in /var so the tree
# is "effectively empty" at seal time and the bootc var-tmpfiles lint (run
# below) stays happy. We clear the *contents* but keep the directories: /var/lib
# in particular must ship so it seeds the runtime /var state dir already labeled.
# Removing /var/lib outright leaves first-boot to create it before SELinux policy
# is loaded, landing it unlabeled_t and breaking systemd-random-seed/tpm2-setup
# (which race ahead of the post-policy tmpfiles pass) on the very first boot.
# Agent home contents are recreated by flightctl-sealed.conf at boot.
RUN --network=none --mount=type=tmpfs,target=/run --mount=type=tmpfs,target=/tmp \
    find /var/log /var/lib /var/cache /var/home/flightctl -mindepth 1 -delete

# ---------------------------------------------------------------------------
# Stage: sealer — compute composefs digest and build the signed UKI
# ---------------------------------------------------------------------------
# FROM tools so ukify, sbsign, and all their deps are natively available.
# The penultimate tree is mounted read-only; the sealer never modifies it.
# We run the target's bootc (not the tools image's) to compute the composefs
# digest, ensuring it matches what bootc install will expect at deploy time.
FROM tools AS sealer
ARG console_kargs
RUN --network=none --mount=type=tmpfs,target=/run --mount=type=tmpfs,target=/tmp \
    --mount=type=bind,from=penultimate,target=/target \
    --mount=type=secret,id=secureboot_key \
    --mount=type=secret,id=secureboot_cert <<EORUN
set -xeuo pipefail
mkdir -p /out
/target/usr/bin/bootc container ukify --rootfs /target \
  --karg rw \
  --karg ${console_kargs} \
  --karg systemd.journald.forward_to_console=1 \
  -- \
  --signtool systemd-sbsign \
  --secureboot-private-key /run/secrets/secureboot_key \
  --secureboot-certificate /run/secrets/secureboot_cert \
  --no-sign-kernel \
  --output /out/uki.efi
ls -lh /out/
EORUN

# Place the UKI at its final /boot location, keyed by kernel version.
# Read kver from the sealed tree rather than the tools image to avoid coupling.
RUN --network=none --mount=type=tmpfs,target=/run --mount=type=tmpfs,target=/tmp \
    --mount=type=bind,from=penultimate,target=/target <<EORUN
set -xeuo pipefail
kver=$(ls /target/usr/lib/modules)
mkdir -p /out/boot/EFI/Linux
mv /out/uki.efi "/out/boot/EFI/Linux/${kver}.efi"
EORUN

# Run the linter against the sealed tree.
RUN --network=none --mount=type=tmpfs,target=/run --mount=type=tmpfs,target=/tmp \
    --mount=type=bind,from=penultimate,target=/target \
    /target/usr/bin/bootc container lint --rootfs /target --fatal-warnings

# ---------------------------------------------------------------------------
# Final image: clean sealed rootfs + the signed UKI in /boot
# ---------------------------------------------------------------------------
FROM penultimate
# Add in the signed UKI. bootc's install path auto-selects its composefs
# bootloader backend (bootctl, not bootupd) when it finds a UKI at exactly
# /boot/EFI/Linux/*.efi — which is also why we can drop bootupd above.
COPY --from=sealer /out/boot /boot
# Required + suggested metadata
LABEL containers.bootc 1
ENV container=oci
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
