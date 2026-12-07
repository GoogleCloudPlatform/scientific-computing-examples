# Rucio Multi-Site Scientific Data Management on Google Cloud

This [Google Cloud Cluster Toolkit](https://github.com/GoogleCloudPlatform/cluster-toolkit) example deploys **Rucio** and **FTS3** on Google Kubernetes Engine (GKE) across **two GCP projects** with a mixed storage topology, enabling automated bidirectional scientific data replication between sites:

- **Site 1 (`SITE1_XROOTD`, Project 1):** Dual-protocol XRootD + HTTPS/WebDAV (`root://` and `davs://`) storage element backed by durable GKE POSIX Persistent Disk storage, co-located with the central Rucio control plane (official Rucio Helm charts: `rucio-server`, `rucio-daemons`, `rucio-webui`), PostgreSQL, and FTS3.
- **Site 2 (`SITE2_GCS`, Project 2):** Google Cloud Storage (GCS) bucket in a second GCP project (and optionally a second region, defaulting to `us-east1`), integrated **keylessly** via GKE Workload Identity (a Project 1 GSA granted cross-project bucket-scoped `roles/storage.objectUser` on Project 2's bucket) and an HTTPS WebDAV-to-GCS gateway (`rclone serve webdav`) — zero static service account keys or HMAC keys required, fully compatible with `constraints/iam.disableServiceAccountKeyCreation`.

## Architecture

```mermaid
flowchart LR
  subgraph P1["Project 1 (us-central1) — Control Plane & Site 1"]
    subgraph GKE["GKE Cluster (Dataplane V2 & Workload Identity)"]
      SVC["Rucio Server & WebUI\n(Official Helm Charts)"]
      DMN["Rucio Daemons\n(Conveyor, Judge, Reaper, ftsRenewal)"]
      PG[("PostgreSQL\nRucio Catalog")]
      FTS["FTS3 Server :8446\n+ MySQL ftsdb"]
      XRD["Site 1 RSE: SITE1_XROOTD\nXRootD + WebDAV :1094"]
      PVC[("GKE POSIX Disk\n/rucio PVC")]
      GW["Site 2 Keyless Gateway\n(rclone WebDAV :8443)\nKSA: site2-gcs-gateway"]
      CLI["Rucio Client Pod"]
    end
    SA["Least-Privilege GSA\n(Project 1 + WI Binding)"]
  end

  subgraph P2["Project 2 (us-east1) — Site 2"]
    GCS[("Site 2 RSE: SITE2_GCS\nGCS Bucket\n(Uniform Bucket-Level Access)")]
  end

  CLI --> SVC
  SVC --> PG
  DMN --> PG
  DMN -->|"Submit / Poll Transfers"| FTS
  XRD --> PVC
  FTS <-->|"davs:// (XRootD WebDAV)"| XRD
  FTS <-->|"davs:// (Cluster-CA TLS)"| GW
  GW -.->|"Workload Identity"| SA
  GW <-->|"Keyless OAuth2"| GCS
  SA -.->|"Cross-project bucket IAM\n(roles/storage.objectUser)"| GCS
```

### How Transfers Work Between XRootD (Site 1) and GCS (Site 2)

1. **Protocol Compatibility:** Rucio matches transfer schemes using `SCHEME_MAP`. Site 1's XRootD server loads `libXrdHttp.so` and `libXrdHttpTPC.so` alongside native `root://` on port `1094`, serving both local XRootD clients (`root://`) and WAN FTS3 transfers (`davs://`).
2. **Keyless Cross-Project GCS Access (Workload Identity):** Terraform's `site1` deployment group creates a least-privilege Google Service Account (`<deployment_name>-site2-gcs`) in Project 1 (matching the GKE Workload Identity pool project), and the `site2` group binds it to the `site2-gcs-gateway` Kubernetes Service Account via `modules/project/workload_identity_binding` and grants it cross-project `roles/storage.objectUser` scoped strictly to Project 2's bucket. The `site2-gcs-gateway` pod runs `rclone serve webdav`, exposing Site 2's bucket over cluster-internal HTTPS (`davs://site2-gcs:8443`) with zero static JSON or HMAC keys. GKE Dataplane V2 (`enable_dataplane_v2: true`) enforces a `NetworkPolicy` restricting ingress on port `8443` strictly to FTS3, Rucio clients, and Rucio daemons. *(Adjust `site2_gateway_cache_size`, default `10Gi`, if uploading individual files larger than 10 GiB; optional `--auth-mode hmac` is also supported in `bootstrap-sites.sh` for GCP orgs that allow SA HMAC keys.)*
3. **Ephemeral Cluster PKI & Ordered Bootstrap:** No static private keys are checked into this repository. On first deploy, `rucio-pki-init` (run as a Helm `post-install` hook) generates a fresh cluster-unique Grid CA (`/CN=Rucio Cluster Toolkit CA`) and SAN certificates for `server-rucio-server`, `webui-rucio-webui`, `fts`, `xrd1`, `site2-gcs`, and `ruciouser`, storing them directly in Kubernetes Secrets and discarding `ca.key`. Likewise, `rucio-db-init` runs as a `post-install` hook so PostgreSQL schema initialization completes before Rucio services start.

## Directory Layout

```text
rucio-multi-site/
├── rucio-multi-site.yaml              # Multi-project Cluster Toolkit blueprint
├── rucio-multi-site-deployment.yaml   # Deployment variables template
├── manifests/                         # Kubernetes manifests (PKI, DBs, FTS3, Site 1 XRootD, Site 2 GCS Gateway, Client)
├── values/                            # Helm values files for official Rucio charts
└── scripts/
    ├── bootstrap-sites.sh             # Registers RSEs & configures FTS3 (keyless Workload Identity default, or optional --auth-mode hmac)
    └── test-transfer.sh               # Verifies bidirectional SITE1_XROOTD <-> SITE2_GCS transfers
```

## Prerequisites

1. **Two GCP Projects** with billing enabled:
   - **Site 1 (`site1_project_id`):** Enable `serviceusage.googleapis.com` (the `site_apis` group enables `compute.googleapis.com`, `container.googleapis.com`, `iam.googleapis.com`, and `storage.googleapis.com`; pre-enabling them lets `gcluster create` API validators pass on the first run).
   - **Site 2 (`site2_project_id`):** Enable `serviceusage.googleapis.com` (the `site_apis` group automatically enables `storage.googleapis.com` in Project 2).
2. **IAM Permissions:** Your deploying identity needs permissions to create VPC, GKE, and IAM service accounts / Workload Identity bindings in Site 1 (`site1_project_id`), and GCS buckets + bucket-level IAM bindings (`roles/storage.objectUser`) in Site 2 (`site2_project_id`). No service account key or HMAC key creation permissions are needed in the default keyless mode.
3. **Local Tools:**
   - [Cluster Toolkit (`gcluster`) `v1.109.0+`](https://github.com/GoogleCloudPlatform/cluster-toolkit) built from source (`make`)
   - `gcloud`, `kubectl`, and `python3`
   - Authenticated GCP credentials (`gcloud auth login` and `gcloud auth application-default login`)

## Step 1: Configure Deployment Variables

Copy `rucio-multi-site-deployment.yaml` (or edit a local untracked copy) and set your Site 1 and Site 2 GCP project IDs, authorized CIDR, and strong passwords (use URL- and YAML-safe characters such as `[A-Za-z0-9_-]` for `rucio_db_password`; keep `deployment_name` at 20 characters or fewer):

```yaml
ai_assisted: true
vars:
  deployment_name: rucio-demo
  site1_project_id: my-site1-project
  site1_region: us-central1
  site1_zone: us-central1-a
  site1_authorized_cidr: <your-public-ip>/32
  site2_project_id: my-site2-project
  site2_region: us-east1
  rucio_db_password: <strong-db-password>
  rucio_admin_password: <strong-admin-password>
```

> **Note:** Cluster Toolkit's built-in default provider and validators automatically inherit `project_id`, `region`, and `zone` from `site1_project_id`, `site1_region`, and `site1_zone`. Ensure your credentials also have access to `site2_project_id`. By default, `rucio_service_type` is `ClusterIP` so services are not exposed to the public internet.

## Step 2: Validate and Deploy with Cluster Toolkit

From your `cluster-toolkit` repository root:

```bash
EXAMPLE_DIR=/path/to/scientific-computing-examples/cluster-toolkit-examples/rucio-multi-site

# 1. Validate blueprint syntax, module wiring, and Site 1 APIs/quotas
./gcluster create "${EXAMPLE_DIR}/rucio-multi-site.yaml" \
  -d /path/to/your-rucio-deployment.yaml -w

# 2. Deploy all 6 groups (site_apis -> site1 -> site2 -> platform -> rucio_core -> rucio_services)
./gcluster deploy rucio-demo
```

Note the Terraform outputs printed at the end of `site1` (`service_account_email_site2_gcs_service_account`) and `site2` (`gcs_bucket_name_site2_gcs_bucket`).

## Step 3: Bootstrap Both Sites (RSEs, Protocols, and Quotas)

Run the bootstrap script to register `SITE1_XROOTD` and the keyless `SITE2_GCS` endpoint in Rucio and configure bidirectional distances and quotas:

```bash
"${EXAMPLE_DIR}/scripts/bootstrap-sites.sh" \
  --site1-project my-site1-project \
  --site1-region us-central1 \
  --deployment-name rucio-demo \
  --namespace rucio
```

*(By default this uses keyless Workload Identity via `site2-gcs:8443`. Pass `--auth-mode hmac` only if you specifically want direct `storage.googleapis.com` S3 signed URLs in a project that allows SA HMAC keys.)*

## Step 4: Run Bidirectional Transfer Tests

Execute the end-to-end verification script:

```bash
"${EXAMPLE_DIR}/scripts/test-transfer.sh" --namespace rucio
```

This script verifies both directions:
1. **Project 1 → Project 2 (`SITE1_XROOTD` → `SITE2_GCS`):** Uploads a 5 MiB dataset to Site 1's XRootD/POSIX Persistent Disk, adds a Rucio replication rule targeting `SITE2_GCS`, waits for FTS3 + Rucio daemons to reach `STATE: OK`, and confirms the object exists in Project 2's GCS bucket via `gcloud storage ls`.
2. **Project 2 → Project 1 (`SITE2_GCS` → `SITE1_XROOTD`):** Uploads a 5 MiB dataset to Project 2's GCS bucket (via the keyless `davs://site2-gcs:8443` WebDAV gateway in default mode, or via a Rucio pre-signed S3 URL in `--auth-mode hmac`), adds a replication rule targeting `SITE1_XROOTD`, waits for `STATE: OK`, and verifies the file physically landed in `/rucio` on Site 1's XRootD pod.

## Accessing the Rucio WebUI and Interactive Client

Find the Rucio services:

```bash
kubectl -n rucio get svc server-rucio-server webui-rucio-webui
```

- **Default (`rucio_service_type: ClusterIP`):** Forward port `443` locally and open `https://localhost:8443` (accept the self-signed cluster CA warning; matches the default `rucio_webui_nextauth_url: "https://localhost:8443"`):

```bash
kubectl -n rucio port-forward svc/webui-rucio-webui 8443:443
```

- **Optional (`rucio_service_type: LoadBalancer`):** If your org allows external LoadBalancers, set `rucio_service_type: LoadBalancer` and update `rucio_webui_nextauth_url` to your external URL (e.g., `https://<WEBUI_EXTERNAL_IP>` or DNS name).

Sign in with `userpass` using `rucio_admin_username` / `rucio_admin_password` (account: `root`).

- Or shell into the pre-configured Rucio client pod:

```bash
kubectl -n rucio exec -it deployment/rucio-client -- /bin/bash
rucio whoami
rucio rse list
```

## Cleanup / Teardown

Destroy all Cluster Toolkit resources across both projects (no static SA/HMAC keys to clean up in the default keyless mode):

```bash
./gcluster destroy rucio-demo
```

*(If you ran with optional `--auth-mode hmac`, deactivate and delete the printed HMAC key in the GSA's owning project (`site1_project_id`) first with `gcloud storage hmac update <HMAC_ACCESS_ID> --deactivate --project my-site1-project` and `gcloud storage hmac delete <HMAC_ACCESS_ID> --project my-site1-project`.)*
