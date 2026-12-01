# Sealed RHEL 10 bootc image build

This repository builds a sealed RHEL 10 bootc operating system image and publishes it to GitHub Container Registry (GHCR) using GitHub Actions. It extends the original image mode build template with a composefs root filesystem, a signed systemd-boot bootloader, and a signed Unified Kernel Image (UKI).

The main build uses [Containerfile](Containerfile) and [.github/workflows/build_rhel_bootc.yml](.github/workflows/build_rhel_bootc.yml). Its default base image is `registry.redhat.io/rhel10/rhel-bootc:10.3`.

## What sealing adds

The build computes a composefs digest of the prepared filesystem and embeds it in the UKI alongside the kernel, initramfs, and kernel command line. Both systemd-boot and the UKI are signed with your Secure Boot key. With that certificate trusted by the target's UEFI firmware and Secure Boot enabled, the boot chain authenticates the expected filesystem digest; composefs and fs-verity verify the image contents. See the upstream [sealed image documentation](https://bootc.dev/bootc/building/bootc-sealed-images.7.html).

Sealing protects integrity; it does not encrypt the image or mutable application data. Runtime state such as `/var` is outside the sealed image content. Secure Boot must be enabled to authenticate the UKI: booting with it disabled loses that link in the trust chain.

## Containerfile stages

The filesystem must be prepared before its digest is calculated. The build uses separate stages so the UKI assembly toolbox and temporary build files stay out of the final filesystem.

| Stage | Purpose |
| --- | --- |
| `base` | Select the RHEL 10 bootc base image. |
| `target-base` | Split the Red Hat RPM public key bundle into individual keys, then reconstruct a clean filesystem with `bootc-base-imagectl build-rootfs --manifest=standard`. Install `extra_packages` here. |
| `boot-rpms` | Download `systemd-boot-unsigned` and any required RPM dependencies for installation without network access. |
| `tools` | Install `systemd-ukify` into a separate build toolbox. This stage is not inherited by the final image. |
| `base-rootfs` | Start `FROM scratch`, copy the reconstructed filesystem, remove `bootupd` and `shim-x64`, and install the downloaded bootloader RPMs offline with signature checking enabled. |
| `penultimate` | Set ext4 as the default installation filesystem, apply host configuration, sign systemd-boot, and clear package bookkeeping from `/var/log`, `/var/lib`, and `/var/cache` while retaining the directories. |
| `sealer` | Mount `penultimate` read-only, use its `bootc container ukify` to calculate the digest and create the signed UKI, then run `bootc container lint --rootfs /target --fatal-warnings`. |
| Final image | Inherit `penultimate` and copy only the generated UKI to `/boot/EFI/Linux/<kernel-version>.efi`. Add the bootc container metadata and init command. |

Network access is used in `target-base`, `boot-rpms`, and `tools`. Every subsequent `RUN` explicitly uses `--network=none`. The signed bootloader is included in the tree before the digest is calculated. `systemd-sbsign` comes from the base systemd package; `systemd-ukify` is installed only in `tools` from RHEL AppStream. No EPEL or CRB repository is used.

## Configure GitHub Actions

Use this repository as a template or fork it into your GitHub account, enable Actions, and configure the following repository secrets under **Settings → Secrets and variables → Actions**.

| Secret | Required value |
| --- | --- |
| `RHT_ORGID` | Red Hat organization ID for subscription registration. |
| `RHT_ACT_KEY` | Activation key name granting access to the required RHEL repositories. |
| `SOURCE_REGISTRY_USER` | Registry service account username for `registry.redhat.io`. |
| `SOURCE_REGISTRY_PASSWORD` | Registry service account password/token. |
| `SECUREBOOT_KEY` | Complete PEM contents of the Secure Boot signing private key, usable without an interactive passphrase prompt. |
| `SECUREBOOT_CERT` | Complete PEM contents of the matching X.509 signing certificate. |

Subscription access and registry access are separate: the activation key enables RHEL package access during the build, while the registry service account permits pulling the base image. See Red Hat's [activation key guide](https://docs.redhat.com/en/documentation/subscription_central/1-latest/html/getting_started_with_activation_keys_on_the_hybrid_cloud_console/assembly-creating-managing-activation-keys#proc-creating-act-keys-console_) and [registry authentication guide](https://access.redhat.com/RegistryAuthentication#registry-service-accounts-for-shared-environments-4).

### Secure Boot signing material

Supply your UEFI Secure Boot `db` signing key and its matching certificate. The secrets contain the file contents, including the PEM headers and footers, rather than paths or base64-encoded copies. For example, with GitHub CLI authenticated to your repository:

```bash
gh secret set SECUREBOOT_KEY < /absolute/path/to/sb-db.key
gh secret set SECUREBOOT_CERT < /absolute/path/to/db.crt
```

Alternatively the above can be done using the Github webUI by copying the contents of the key files into the repo Settings > Secrets and variables > Actions > create two new repository secrets SECUREBOOT_KEY and SECUREBOOT_CERT.

The workflow exposes these two secrets only to the Buildah build step, which maps them to build secret IDs `secureboot_key` and `secureboot_cert`. Signing commands read them from `/run/secrets/secureboot_key` and `/run/secrets/secureboot_cert`. They are not copied into image layers; the resulting signed EFI binaries are included in the image.

Keep signing material outside the repository and build context. The existing `.gitignore` does not exclude key files. The target firmware must separately trust the signing certificate in its Secure Boot `db`; the workflow does not enroll certificates or configure firmware keys.

GitHub supplies `GITHUB_TOKEN` automatically for GHCR authentication. The main workflow requests `contents: write` and `packages: write`; ensure your repository or organization allows those workflow permissions and that the token can write to the destination package.

## Run the OS image build

In **Actions**, select **Build RHEL bootc image with GHA**, choose **Run workflow**, and select the branch to build. Alternatively, pushing any Git tag triggers the workflow. Ordinary branch pushes do not trigger it.

The job runs in a privileged UBI 10 container on `ubuntu-latest`. It installs Podman, Buildah, Skopeo, and `fuse-overlayfs`, configures nested container storage, registers for subscription access, builds the image, and pushes it to GHCR. Subscription cleanup uses `if: always()` to attempt unregistration even if an earlier step fails.

The build grants extra capabilities and access to `/dev/fuse`, uses chroot isolation, and relaxes SELinux, seccomp, and AppArmor restrictions for the build step. These settings support the nested containers and bubblewrap operations used to reconstruct the root filesystem.

By default, the destination is:

```text
ghcr.io/<github.actor>/<repository-name>:<tag>
```

Each successful build publishes these tags:

| Tag | Value |
| --- | --- |
| `latest` | Replaced by each successful build. |
| Commit | Full `${{ github.sha }}` of the build, not a shortened SHA. |
| Ref | `${{ github.ref_name }}`: the selected branch for a manual run, or the Git tag for a tag push. |

The namespace comes from the actor running the workflow, which may differ from the repository owner in a shared repository. Review `DEST_IMAGE` for your intended GHCR namespace. Use lowercase image names and ref names that are valid container tags, such as `main` or `v1.0.0`; refs containing `/` are unsuitable for the current tag configuration. A manual rebuild of the same branch replaces its branch tag.

### Main workflow settings

These values are defined in the workflow's `env` block rather than read from repository Actions variables.

| Setting | Current value or source |
| --- | --- |
| `SMDEV_CONTAINER_OFF` | `1`; disables Subscription Manager container passthrough. |
| `RHT_ORGID`, `RHT_ACT_KEY` | Corresponding repository secrets. |
| `SOURCE_REGISTRY_HOST` | `registry.redhat.io`. |
| `SOURCE_REGISTRY_USER`, `SOURCE_REGISTRY_PASSWORD` | Corresponding repository secrets. |
| `CONTAINERFILE` | `Containerfile`. |
| `DEST_IMAGE` | `${{ github.actor }}/${{ github.event.repository.name }}`. |
| `TAGLIST` | `latest ${{ github.sha }} ${{ github.ref_name }}`. |
| `DEST_REGISTRY_HOST` | `ghcr.io`. |
| `DEST_REGISTRY_USER`, `DEST_REGISTRY_PASSWORD` | `${{ github.actor }}` and `${{ secrets.GITHUB_TOKEN }}`. |

## Customize and rebuild

The Containerfile accepts these build arguments:

| Argument | Default | Purpose |
| --- | --- | --- |
| `base` | `registry.redhat.io/rhel10/rhel-bootc:10.3` | Base image used by the build stages. |
| `extra_packages` | `vim-enhanced` | Space-separated extra packages installed while reconstructing the target filesystem. |
| `console_kargs` | `console=hvc0,115200` | Console argument baked into the signed UKI. For a serial console, use an appropriate value such as `console=ttyS0,115200`. |

The GitHub workflow currently uses these defaults. To override them in CI, add `build-args` to the `redhat-actions/buildah-build@v3` step. Additional application files and host configuration belong in `penultimate`, before the bootloader signing and `/var` cleanup steps. Fetch additional packages in the network-enabled stages so later stages can remain offline.

Any change to sealed filesystem content or the UKI command line requires rebuilding the image and signing a new UKI. Keep the final stage limited to adding the generated UKI and container metadata; filesystem changes after sealing can invalidate the embedded digest.

### Local container build

On a suitably configured Linux host with rootful Podman, RHEL package entitlement access, and registry authentication, the equivalent container build is:

```bash
sudo podman login registry.redhat.io
sudo podman build \
  --cap-add=all \
  --security-opt=label=type:container_runtime_t \
  --device /dev/fuse \
  --secret id=secureboot_key,src=/absolute/path/to/sb-db.key \
  --secret id=secureboot_cert,src=/absolute/path/to/db.crt \
  --build-arg extra_packages="vim-enhanced" \
  --build-arg console_kargs="console=ttyS0,115200" \
  -f Containerfile \
  -t localhost/sealed-host:latest .
```

This builds the OCI operating system image. Installing it to a disk is a separate step. The Containerfile comments mention a Justfile, but this repository does not include one; invoke Podman directly or use the Actions workflow.

## Deployment requirements and verification

The current Containerfile signs the x86_64 systemd-boot EFI binary. Deploy to a compatible UEFI system or VM with the signing certificate trusted and Secure Boot enabled. Use an ext4 backing root filesystem with fs-verity enabled. The image sets this installation default in `/usr/lib/bootc/install/00-ext4-default.toml`; explicit disk-builder configuration must agree with it. XFS cannot provide the fs-verity enforcement required by this sealed image. See the upstream [composefs backend documentation](https://bootc.dev/bootc/bootc-composefs.7.html).

After installation and boot, inspect the running deployment:

```bash
sudo bootc status
sudo bootctl status
cat /proc/cmdline
```

Confirm the expected image in `bootc status`, systemd-boot and enabled Secure Boot in `bootctl status`, and a composefs digest argument in the kernel command line. The digest argument's spelling depends on the bootc version. These checks complement the build-time lint; a successful container build alone does not verify firmware enrollment or a booted deployment.

## Disk and ISO workflows: changes still needed

The repository also contains disk-image workflows inherited from the basic image mode build. Their current settings need alignment before using them for sealed deployments:

| File | Current behavior and limitation |
| --- | --- |
| [build_rhel_qcow2.yml](.github/workflows/build_rhel_qcow2.yml) | Reads the GHCR image tagged with `github.ref_name`, requests `bootc_default_fs: xfs`, and uploads `output/disk.qcow2` as artifact `rhel-images`. It does not read `config.toml`. Change the root filesystem to ext4 and verify sealed UKI support in the selected builder. |
| [build_rhel_iso.yml](.github/workflows/build_rhel_iso.yml) | Reads the GHCR image tagged with `github.ref_name`, runs the RHEL 10 bootc image builder with `config.toml`, and uploads `installer.iso` as artifact `rhel-images`. Its mounted disk configuration still specifies an XFS root. |
| [config.toml](config.toml) | Defines an LVM disk layout with an XFS root logical volume. The root needs ext4 with fs-verity support for this image. |
| [Containerfile.containerdisk](Containerfile.containerdisk) | Wraps the QCOW2 at `/disk/` for OpenShift Virtualization. The QCOW2 workflow publishes it to the same GHCR repository with tags `latestdiskimage` and `github.sha`. The SHA tag overlaps the OS image's tag and can overwrite it. |

All three workflows respond independently to tag pushes and manual dispatch. There is no dependency ensuring that the OS image is published before QCOW2 or ISO conversion starts. For a controlled run, build and publish the OS image first, then manually run a conversion workflow against the same ref after correcting its sealed-image settings. Use separate image repositories or distinct tags for OS images and container disks to avoid the SHA tag collision.

[README-buildhost.md](README-buildhost.md) and [configure-build-host.yml](configure-build-host.yml) retain older RHEL 9 builder and upstream repository references; they are not a current sealed-image setup guide. [Containerfile.httpd](Containerfile.httpd) is a separate legacy application example and is not used by the main workflow.
