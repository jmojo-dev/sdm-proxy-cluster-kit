# Worker kit design

The kit delivers a standalone Bash 4.2+ program to Linux systemd hosts. All three modes run from the same verified artifact. Interactive prompts read from the terminal, including when an administrator uses the paste delivery method.

## Host privileges

Root manages the administrative directory, downloads, systemd unit, environment file, backups and transcripts. The service account manages worker state in `/home/sdm/.sdm` and executes the installed CLI. Root stages administrative files under `/opt/sdm-proxy-cluster-kit`. The worker CLI lives under `/opt/strongdm/bin`. Keep those directory trees separate when modifying the installer.

## Installation

Collect the region, bind address and credentials before provisioning. Obtain CLI metadata from the selected control-plane region over HTTPS and verify the archive digest before use. Preserve the existing worker identity on repair. Verify sensitive backups before replacing a foreign service. Seal supplied credentials as the service account and require successful verification before startup. The installer preserves host SELinux enforcement.

Installation records pending work before changing the worker. A retry resumes provisioning or activates the changed files, then checks the live invocation for both worker startup and initial authsync. Managed worker updates retain unrelated settings in the systemd environment file. An existing sealed Delinea pair is reused until the operator requests rotation.

Foreign replacement keeps the original files in root-only directories on their own filesystems during the switch and records service activity and enablement links. If the candidate fails, rollback restores those files and services. The next install completes recovery after an interruption. Once the candidate passes readiness and credential checks, the installer commits its replacement history and removes the temporary copies.

Egress through an HTTPS proxy is written to the worker's environment file only after the operator agrees. Proxy credentials are never printed and stay in that root-only file, because the worker reads proxy settings only from its environment. A proxy CA joins the system CAs in a kit-owned bundle for the worker; the host trust store is left alone.

A changed cluster key is a rotation, not a re-install. The previous sealed file is kept until the new key authenticates. If it doesn't, the previous file is restored and verified again, and an interrupted rotation completes on the next run.

## Diagnostics

Check mode inspects the worker and reports likely fixes. Live vault authentication requires an explicit choice and an independently supplied HTTPS destination. Temporary debug uses a runtime unit override and an independent systemd timer to restore the previous configuration after interruption. Debug restarts can interrupt sessions. The journal and kit transcripts may contain sensitive operational information.

The Advertised Address test resolves and connects the way a client would, but runs from inside the network, so it reports a pass as necessary rather than sufficient. JSON output carries one document on stdout and keeps the human report on stderr, with the same exit codes as text output.

The support bundle never reads the sealed secrets file or the worker identity. It redacts the environment file as it collects it, then makes a second pass over every collected file for secret-looking values, bearer tokens and URL credentials.

## Removal

Removal acts only on an install the kit recorded, behind a typed confirmation or an explicit variable. It keeps the kit, its logs and backups unless the operator asks to purge them, and never touches backups or other StrongDM services. Rerunning it finishes an interrupted removal.

## Delivery

Build the standalone script, bootstrap and paste payload from the same source. Verify the artifact against its immutable release attestation or an independently trusted digest before use. Embedded checksums protect transfers and pasted content against corruption.

The build is byte-reproducible, so CI can require that committed artifacts match a rebuild of the committed source; that is what ties the digest printed in the README to the released installer. Releases come only from a tag that matches the version, after CI passes and a maintainer approves the release environment. The workflow attests build provenance, publishes an immutable release, and verifies what it published.
