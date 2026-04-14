# OTel Collector on Cloud Run 구성 가이드

> OpenTelemetry Collector를 Cloud Run에 배포하고,
> Cloud Logging → Log Sink → BigQuery 파이프라인으로 GenAI 트레이스를 실시간 수집하는 구성 가이드

---

## 목차

1. [아키텍처 개요](#1-아키텍처-개요)
2. [사전 준비](#2-사전-준비)
3. [OTel Collector 설정 파일 작성](#3-otel-collector-설정-파일-작성)
4. [Docker 이미지 빌드 및 Push](#4-docker-이미지-빌드-및-push)
5. [Cloud Run 배포](#5-cloud-run-배포)
6. [Cloud Logging 확인](#6-cloud-logging-확인)
7. [Log Sink → BigQuery 구성](#7-log-sink--bigquery-구성)
8. [데이터 소스 연결](#8-데이터-소스-연결)
9. [BigQuery 분석 쿼리](#9-bigquery-분석-쿼리)
10. [Terraform 구성](#10-terraform-구성)
11. [운영 및 트러블슈팅](#11-운영-및-트러블슈팅)

---

## 1. 아키텍처 개요

### 1-1. 파이프라인 전체 흐름

```
┌────────────────────────────────────────────────────────────┐
│                       데이터 소스                            │
│                                                            │
│  ┌──────────────────┐         ┌──────────────────┐         │
│  │ GenAI App        │         │ Claude Code      │         │
│  │ + OpenLLMetry    │         │ + 내장 OTel      │         │
│  │                  │         │                  │         │
│  │  Vertex AI       │         │  Vertex AI       │         │
│  │  (Gemini/Claude) │         │  (Claude)        │         │
│  └────────┬─────────┘         └────────┬─────────┘         │
│           │ OTLP/HTTP                  │ OTLP/HTTP         │
│           └────────────┬───────────────┘                   │
│                        ▼                                   │
│           ┌────────────────────────┐                       │
│           │  OTel Collector        │  ← Cloud Run          │
│           │  (contrib image)       │     Port: 4318        │
│           │                        │                       │
│           │  receiver: otlp/http   │                       │
│           │  processor: batch      │                       │
│           │  exporter: googlecloud │                       │
│           └────────────┬───────────┘                       │
│                        │                                   │
└────────────────────────┼───────────────────────────────────┘
                         │ Cloud Logging API (실시간)
                         ▼
                ┌─────────────────┐
                │  Cloud Logging  │
                │                 │
                │  logName:       │
                │  "otel-genai-   │
                │   traces"       │
                └────────┬────────┘
                         │ Log Router
                         ▼
                ┌─────────────────┐
                │  Log Sink       │
                │                 │
                │  Streaming      │
                │  Insert (수 초)  │
                └────────┬────────┘
                         │
                         ▼
                ┌─────────────────┐
                │  BigQuery       │
                │                 │
                │  파티션 테이블    │
                │  + 분석 뷰       │
                └─────────────────┘
```

### 1-2. 지연시간

| 구간 | 지연 | 방식 |
|------|------|------|
| App/Claude Code → OTel Collector | 즉시 | OTLP HTTP |
| Collector 내부 버퍼링 | 최대 5초 | batch processor |
| Collector → Cloud Logging | 즉시 | Cloud Logging API |
| Cloud Logging → BigQuery | 수 초 | Streaming Insert |
| **전체 end-to-end** | **약 10~15초** | **실시간** |

### 1-3. 왜 Cloud Logging 경유인가?

OTel Collector에서 BigQuery로 직접 보내는 `googlebigquery` exporter는 contrib에서 공식 제공하지 않습니다. Cloud Logging을 경유하면:

- `googlecloud` exporter가 **공식 지원, 안정적**
- Cloud Logging의 **Log Sink가 Streaming Insert**로 실시간 전송
- Cloud Logging 자체에서도 **즉시 조회/필터** 가능
- **Cloud Trace, Cloud Monitoring**에도 동시 전송 가능
- Log Sink 전송 실패 시 **최대 24시간 자동 재시도**

---

## 2. 사전 준비

### 2-1. 필수 API 활성화

```bash
gcloud services enable run.googleapis.com
gcloud services enable artifactregistry.googleapis.com
gcloud services enable logging.googleapis.com
gcloud services enable cloudtrace.googleapis.com
gcloud services enable monitoring.googleapis.com
gcloud services enable bigquery.googleapis.com
```

### 2-2. 작업 디렉토리 생성

```bash
mkdir -p otel-collector && cd otel-collector
```

---

## 3. OTel Collector 설정 파일 작성

### 3-1. 기본 설정

```yaml
# otel-collector-config.yaml

receivers:
  otlp:
    protocols:
      http:
        endpoint: "0.0.0.0:4318"
        cors:
          allowed_origins: ["*"]

processors:
  batch:
    timeout: 5s
    send_batch_size: 100
    send_batch_max_size: 500

  # 리소스 속성 추가 (환경 구분 등)
  resource:
    attributes:
      - key: "deployment.environment"
        value: "production"
        action: upsert

exporters:
  googlecloud:
    project: "PROJECT_ID"

    log:
      default_log_name: "otel-genai-traces"

    trace:
      attribute_mappings: []

  # 디버깅용 (배포 후 확인 시 활성화)
  # debug:
  #   verbosity: detailed

service:
  pipelines:
    traces:
      receivers: [otlp]
      processors: [batch, resource]
      exporters: [googlecloud]

    logs:
      receivers: [otlp]
      processors: [batch, resource]
      exporters: [googlecloud]

    metrics:
      receivers: [otlp]
      processors: [batch, resource]
      exporters: [googlecloud]

  # Collector 자체 헬스체크
  extensions: [health_check]

extensions:
  health_check:
    endpoint: "0.0.0.0:13133"
```

### 3-2. 설정 옵션 설명

| 설정 | 값 | 설명 |
|------|-----|------|
| `receivers.otlp.protocols.http.endpoint` | `0.0.0.0:4318` | Cloud Run은 HTTP만 지원, gRPC(4317) 사용 불가 |
| `processors.batch.timeout` | `5s` | 최대 5초 대기 후 전송 (줄이면 더 실시간) |
| `processors.batch.send_batch_size` | `100` | 100건 모이면 즉시 전송 |
| `exporters.googlecloud.log.default_log_name` | `otel-genai-traces` | Cloud Logging에서 이 이름으로 조회 |
| `extensions.health_check` | `:13133` | Cloud Run 헬스체크용 |

### 3-3. batch processor 튜닝

| 시나리오 | timeout | send_batch_size | 설명 |
|----------|---------|-----------------|------|
| **실시간 중시** | `1s` | `50` | 지연 최소화, API 호출 증가 |
| **기본 (권장)** | `5s` | `100` | 실시간과 비용의 균형 |
| **비용 중시** | `10s` | `500` | API 호출 최소화, 지연 증가 |

---

## 4. Docker 이미지 빌드 및 Push

### 4-1. Dockerfile

```dockerfile
FROM otel/opentelemetry-collector-contrib:0.120.0

COPY otel-collector-config.yaml /etc/otelcol-contrib/config.yaml
```

> `latest` 대신 **특정 버전 태그** 사용을 권장합니다. 프로덕션 안정성을 위해 버전을 고정하세요.

### 4-2. Artifact Registry 저장소 생성

```bash
gcloud artifacts repositories create otel \
  --repository-format=docker \
  --location=us-central1 \
  --description="OpenTelemetry Collector images"
```

### 4-3. 빌드 및 Push

```bash
# Docker 인증 설정
gcloud auth configure-docker us-central1-docker.pkg.dev

# 빌드
docker build -t us-central1-docker.pkg.dev/PROJECT_ID/otel/collector:v1 .

# Push
docker push us-central1-docker.pkg.dev/PROJECT_ID/otel/collector:v1
```

**Cloud Build 사용 시 (Docker 로컬 설치 불필요):**

```bash
gcloud builds submit \
  --tag=us-central1-docker.pkg.dev/PROJECT_ID/otel/collector:v1 \
  .
```

---

## 5. Cloud Run 배포

### 5-1. Service Account 생성 및 권한 부여

```bash
# SA 생성
gcloud iam service-accounts create otel-collector \
  --display-name="OTel Collector for GenAI Monitoring"

# Cloud Logging 쓰기
gcloud projects add-iam-policy-binding PROJECT_ID \
  --member="serviceAccount:otel-collector@PROJECT_ID.iam.gserviceaccount.com" \
  --role="roles/logging.logWriter"

# Cloud Trace 쓰기
gcloud projects add-iam-policy-binding PROJECT_ID \
  --member="serviceAccount:otel-collector@PROJECT_ID.iam.gserviceaccount.com" \
  --role="roles/cloudtrace.agent"

# Cloud Monitoring 메트릭 쓰기
gcloud projects add-iam-policy-binding PROJECT_ID \
  --member="serviceAccount:otel-collector@PROJECT_ID.iam.gserviceaccount.com" \
  --role="roles/monitoring.metricWriter"
```

### 5-2. Cloud Run 배포

```bash
gcloud run deploy otel-collector \
  --image=us-central1-docker.pkg.dev/PROJECT_ID/otel/collector:v1 \
  --region=us-central1 \
  --port=4318 \
  --memory=512Mi \
  --cpu=1 \
  --min-instances=1 \
  --max-instances=5 \
  --timeout=60 \
  --concurrency=100 \
  --service-account=otel-collector@PROJECT_ID.iam.gserviceaccount.com \
  --no-allow-unauthenticated \
  --set-env-vars="GOMAXPROCS=1"
```

### 5-3. 배포 옵션 설명

| 옵션 | 값 | 설명 |
|------|-----|------|
| `--port` | `4318` | OTLP HTTP 수신 포트 |
| `--min-instances` | `1` | Cold start 방지 (상시 1개 유지) |
| `--max-instances` | `5` | 트래픽 증가 시 최대 5개까지 스케일 |
| `--concurrency` | `100` | 인스턴스당 동시 요청 수 |
| `--no-allow-unauthenticated` | - | 인증 필요 (IAM 기반) |
| `GOMAXPROCS=1` | - | CPU 1코어에 맞춤 (Go 런타임 최적화) |

### 5-4. 배포 확인

```bash
# 서비스 URL 확인
gcloud run services describe otel-collector \
  --region=us-central1 \
  --format='value(status.url)'

# 헬스체크 (인증 필요)
curl -H "Authorization: Bearer $(gcloud auth print-identity-token)" \
  https://otel-collector-xxxxx-uc.a.run.app/v1/traces
```

### 5-5. 인증 방식 선택

**방법 A: 비인증 (내부 네트워크 전용)**

개발/테스트 환경이거나, VPC 내부에서만 접근하는 경우:

```bash
gcloud run deploy otel-collector \
  ... \
  --allow-unauthenticated
```

**방법 B: IAM 인증 (프로덕션 권장)**

`--no-allow-unauthenticated`로 배포 후, 호출 측에 `roles/run.invoker` 부여:

```bash
# GenAI App의 SA에 invoker 권한 부여
gcloud run services add-iam-policy-binding otel-collector \
  --region=us-central1 \
  --member="serviceAccount:GENAI_APP_SA@PROJECT_ID.iam.gserviceaccount.com" \
  --role="roles/run.invoker"
```

**방법 C: VPC Ingress 제한**

같은 VPC 내부에서만 접근 가능하도록 제한:

```bash
gcloud run deploy otel-collector \
  ... \
  --ingress=internal \
  --allow-unauthenticated
```

---

## 6. Cloud Logging 확인

### 6-1. OTel Collector 자체 로그 확인

```
resource.type="cloud_run_revision"
resource.labels.service_name="otel-collector"
```

### 6-2. OTel에서 전달된 GenAI 트레이스 확인

```
logName="projects/PROJECT_ID/logs/otel-genai-traces"
```

### 6-3. Cloud Trace 확인

```
Cloud Console
  → Trace
    → Trace list
      → 필터에서 서비스명 또는 시간 범위 선택
```

### 6-4. gcloud로 확인

```bash
# OTel 로그 조회
gcloud logging read \
  'logName="projects/PROJECT_ID/logs/otel-genai-traces"' \
  --project=PROJECT_ID \
  --freshness=1h \
  --limit=10 \
  --format=json

# Collector 자체 에러 로그 조회
gcloud logging read \
  'resource.type="cloud_run_revision" AND resource.labels.service_name="otel-collector" AND severity>=ERROR' \
  --project=PROJECT_ID \
  --freshness=1h \
  --format=json
```

---

## 7. Log Sink → BigQuery 구성

### 7-1. BigQuery 데이터셋 생성

```bash
bq mk \
  --dataset \
  --location=US \
  --default_table_expiration=7776000 \
  --description="OTel GenAI traces from Cloud Logging" \
  PROJECT_ID:vertex_ai_logs
```

> 이미 Audit Log용 데이터셋이 있으면 같은 데이터셋을 사용할 수 있습니다.

### 7-2. Log Sink 생성

```bash
gcloud logging sinks create otel-genai-to-bq \
  bigquery.googleapis.com/projects/PROJECT_ID/datasets/vertex_ai_logs \
  --log-filter='logName="projects/PROJECT_ID/logs/otel-genai-traces"' \
  --use-partitioned-tables \
  --description="Route OTel GenAI traces to BigQuery"
```

### 7-3. Sink SA 권한 부여

```bash
# Sink의 writer identity 확인
SINK_SA=$(gcloud logging sinks describe otel-genai-to-bq \
  --format='value(writerIdentity)')

echo "Sink SA: $SINK_SA"

# BigQuery 데이터셋에 쓰기 권한 부여
gcloud projects add-iam-policy-binding PROJECT_ID \
  --member="$SINK_SA" \
  --role="roles/bigquery.dataEditor" \
  --condition=None
```

### 7-4. 테이블 자동 생성 확인

OTel 데이터가 도착하면 BigQuery에 테이블이 자동 생성됩니다:

```bash
# 테이블 목록 확인 (데이터 도착 후)
bq ls vertex_ai_logs
```

예상 테이블:

| 테이블명 | 설명 |
|----------|------|
| `otel_genai_traces` | OTel Collector에서 전달된 GenAI 트레이스 |

### 7-5. 실시간 쿼리 시 Streaming Buffer 주의

```sql
-- 실시간 조회: Streaming Buffer 포함
SELECT *
FROM `PROJECT_ID.vertex_ai_logs.otel_genai_traces`
WHERE
  _PARTITIONTIME >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 1 HOUR)
  OR _PARTITIONTIME IS NULL
ORDER BY timestamp DESC
LIMIT 50;

-- 과거 데이터: 파티션 프루닝으로 비용 절감
SELECT *
FROM `PROJECT_ID.vertex_ai_logs.otel_genai_traces`
WHERE
  _PARTITIONTIME >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 7 DAY)
ORDER BY timestamp DESC;
```

---

## 8. 데이터 소스 연결

### 8-1. GenAI 애플리케이션 (OpenLLMetry)

**설치:**

```bash
pip install traceloop-sdk \
  opentelemetry-instrumentation-anthropic \
  opentelemetry-instrumentation-vertexai
```

**Python 코드:**

```python
from traceloop.sdk import Traceloop

# OTel Collector 엔드포인트 지정
Traceloop.init(
    app_name="my-genai-app",
    exporter_endpoint="https://otel-collector-xxxxx-uc.a.run.app",
)

# 이후 Gemini/Claude 호출은 자동으로 트레이스 수집
```

**환경변수로 설정하는 방법:**

```bash
export TRACELOOP_BASE_URL="https://otel-collector-xxxxx-uc.a.run.app"
export TRACELOOP_HEADERS=""  # 인증 헤더 (필요 시)
python my_app.py
```

### 8-2. Claude Code (내장 OTel)

**`~/.claude/settings.json`:**

```json
{
  "env": {
    "OTEL_EXPORTER_OTLP_ENDPOINT": "https://otel-collector-xxxxx-uc.a.run.app",
    "OTEL_EXPORTER_OTLP_PROTOCOL": "http/protobuf",
    "OTEL_LOG_TOOL_DETAILS": "1"
  }
}
```

> Claude Code 재시작 후 적용됩니다.

**수집되는 데이터:**

| 데이터 | 설명 |
|--------|------|
| 세션 Trace | 전체 세션 단위 트레이스 |
| tool_decision | 도구 선택 의사결정 |
| tool_result | 도구 실행 결과, 토큰 사용량 |
| tool_parameters | 도구 파라미터 (`OTEL_LOG_TOOL_DETAILS=1` 필요) |
| Active Time | 실제 작업 시간 |
| speed | Fast mode 여부 |

### 8-3. 표준 OTel SDK 직접 사용 (OpenLLMetry 없이)

OpenLLMetry 없이 표준 OTel SDK만으로 직접 구성하는 경우:

```bash
export OTEL_EXPORTER_OTLP_ENDPOINT="https://otel-collector-xxxxx-uc.a.run.app"
export OTEL_EXPORTER_OTLP_PROTOCOL="http/protobuf"
export OTEL_SERVICE_NAME="my-genai-app"
```

---

## 9. BigQuery 분석 쿼리

OTel 로그의 BigQuery 스키마는 Cloud Logging의 `LogEntry` 구조를 따릅니다. 실제 OTel 데이터는 `jsonPayload` 또는 `textPayload`에 포함됩니다.

### 9-1. 최근 트레이스 조회

```sql
SELECT
  timestamp,
  jsonPayload,
  resource,
  labels
FROM
  `PROJECT_ID.vertex_ai_logs.otel_genai_traces`
WHERE
  _PARTITIONTIME >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 1 HOUR)
  OR _PARTITIONTIME IS NULL
ORDER BY
  timestamp DESC
LIMIT 100;
```

### 9-2. 모델별 호출 통계 (OTel 데이터 기반)

```sql
SELECT
  DATE(timestamp) AS date,
  JSON_VALUE(jsonPayload, '$.attributes.gen_ai.system') AS provider,
  JSON_VALUE(jsonPayload, '$.attributes.gen_ai.request.model') AS model,
  COUNT(*) AS call_count,
  AVG(CAST(JSON_VALUE(jsonPayload, '$.attributes.gen_ai.usage.input_tokens') AS INT64)) AS avg_input_tokens,
  AVG(CAST(JSON_VALUE(jsonPayload, '$.attributes.gen_ai.usage.output_tokens') AS INT64)) AS avg_output_tokens,
  AVG(CAST(JSON_VALUE(jsonPayload, '$.attributes.duration_ms') AS FLOAT64)) AS avg_latency_ms
FROM
  `PROJECT_ID.vertex_ai_logs.otel_genai_traces`
WHERE
  _PARTITIONTIME >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 7 DAY)
GROUP BY
  date, provider, model
ORDER BY
  date DESC, call_count DESC;
```

### 9-3. 토큰 사용량 일별 추이

```sql
SELECT
  DATE(timestamp) AS date,
  JSON_VALUE(jsonPayload, '$.attributes.gen_ai.request.model') AS model,
  SUM(CAST(JSON_VALUE(jsonPayload, '$.attributes.gen_ai.usage.input_tokens') AS INT64)) AS total_input_tokens,
  SUM(CAST(JSON_VALUE(jsonPayload, '$.attributes.gen_ai.usage.output_tokens') AS INT64)) AS total_output_tokens,
  SUM(
    CAST(JSON_VALUE(jsonPayload, '$.attributes.gen_ai.usage.input_tokens') AS INT64) +
    CAST(JSON_VALUE(jsonPayload, '$.attributes.gen_ai.usage.output_tokens') AS INT64)
  ) AS total_tokens
FROM
  `PROJECT_ID.vertex_ai_logs.otel_genai_traces`
WHERE
  _PARTITIONTIME >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 30 DAY)
GROUP BY
  date, model
ORDER BY
  date DESC;
```

> 실제 jsonPayload 구조는 OpenLLMetry / Claude Code가 보내는 span 속성에 따라 다를 수 있습니다. 처음 데이터가 도착하면 `SELECT jsonPayload FROM ... LIMIT 5`로 실제 구조를 확인 후 쿼리를 조정하세요.

---

## 10. Terraform 구성

### 10-1. 파일 구조

```
terraform/otel-collector/
├── main.tf
├── variables.tf
├── terraform.tfvars
├── cloud_run.tf
├── log_sink.tf
├── iam.tf
└── outputs.tf
```

### 10-2. main.tf

```hcl
terraform {
  required_version = ">= 1.5.0"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = ">= 5.0.0"
    }
  }

  backend "gcs" {
    bucket = "YOUR_TERRAFORM_STATE_BUCKET"
    prefix = "otel-collector"
  }
}

provider "google" {
  project = var.project_id
  region  = var.region
}
```

### 10-3. variables.tf

```hcl
variable "project_id" {
  description = "GCP 프로젝트 ID"
  type        = string
}

variable "region" {
  description = "Cloud Run 배포 리전"
  type        = string
  default     = "us-central1"
}

variable "otel_collector_image" {
  description = "OTel Collector Docker 이미지 경로"
  type        = string
}

variable "bigquery_dataset_id" {
  description = "BigQuery 데이터셋 ID (기존 데이터셋 사용 시)"
  type        = string
  default     = "vertex_ai_logs"
}

variable "bigquery_location" {
  description = "BigQuery 데이터셋 위치"
  type        = string
  default     = "US"
}

variable "min_instances" {
  description = "Cloud Run 최소 인스턴스 수"
  type        = number
  default     = 1
}

variable "max_instances" {
  description = "Cloud Run 최대 인스턴스 수"
  type        = number
  default     = 5
}
```

### 10-4. terraform.tfvars

```hcl
project_id           = "my-gcp-project"
region               = "us-central1"
otel_collector_image = "us-central1-docker.pkg.dev/my-gcp-project/otel/collector:v1"
bigquery_dataset_id  = "vertex_ai_logs"
bigquery_location    = "US"
min_instances        = 1
max_instances        = 5
```

### 10-5. cloud_run.tf

```hcl
# ─────────────────────────────────────────────
# 필수 API 활성화
# ─────────────────────────────────────────────
resource "google_project_service" "required_apis" {
  for_each = toset([
    "run.googleapis.com",
    "artifactregistry.googleapis.com",
    "logging.googleapis.com",
    "cloudtrace.googleapis.com",
    "monitoring.googleapis.com",
    "bigquery.googleapis.com",
  ])

  project            = var.project_id
  service            = each.value
  disable_on_destroy = false
}

# ─────────────────────────────────────────────
# Service Account
# ─────────────────────────────────────────────
resource "google_service_account" "otel_collector" {
  account_id   = "otel-collector"
  display_name = "OTel Collector for GenAI Monitoring"
  project      = var.project_id
}

# ─────────────────────────────────────────────
# Cloud Run Service
# ─────────────────────────────────────────────
resource "google_cloud_run_v2_service" "otel_collector" {
  name     = "otel-collector"
  location = var.region
  project  = var.project_id

  template {
    scaling {
      min_instance_count = var.min_instances
      max_instance_count = var.max_instances
    }

    containers {
      image = var.otel_collector_image

      ports {
        container_port = 4318
      }

      resources {
        limits = {
          cpu    = "1"
          memory = "512Mi"
        }
      }

      env {
        name  = "GOMAXPROCS"
        value = "1"
      }

      # 헬스체크
      startup_probe {
        http_get {
          path = "/"
          port = 13133
        }
        initial_delay_seconds = 5
        period_seconds        = 10
        failure_threshold     = 3
      }

      liveness_probe {
        http_get {
          path = "/"
          port = 13133
        }
        period_seconds = 30
      }
    }

    service_account = google_service_account.otel_collector.email
  }

  depends_on = [google_project_service.required_apis]
}
```

### 10-6. log_sink.tf

```hcl
# ─────────────────────────────────────────────
# BigQuery 데이터셋 (새로 생성하는 경우)
# ─────────────────────────────────────────────
resource "google_bigquery_dataset" "otel_logs" {
  dataset_id    = var.bigquery_dataset_id
  project       = var.project_id
  location      = var.bigquery_location
  friendly_name = "OTel GenAI Traces"
  description   = "OpenTelemetry GenAI traces via Cloud Logging"

  default_table_expiration_ms = 90 * 24 * 60 * 60 * 1000  # 90일

  labels = {
    env     = "monitoring"
    purpose = "genai-observability"
  }

  depends_on = [google_project_service.required_apis]
}

# ─────────────────────────────────────────────
# Log Sink: OTel → BigQuery
# ─────────────────────────────────────────────
resource "google_logging_project_sink" "otel_genai" {
  name        = "otel-genai-to-bq"
  project     = var.project_id
  destination = "bigquery.googleapis.com/projects/${var.project_id}/datasets/${google_bigquery_dataset.otel_logs.dataset_id}"

  filter = "logName=\"projects/${var.project_id}/logs/otel-genai-traces\""

  bigquery_options {
    use_partitioned_tables = true
  }

  unique_writer_identity = true
}
```

### 10-7. iam.tf

```hcl
# ─────────────────────────────────────────────
# OTel Collector SA → GCP 서비스 권한
# ─────────────────────────────────────────────
resource "google_project_iam_member" "otel_log_writer" {
  project = var.project_id
  role    = "roles/logging.logWriter"
  member  = "serviceAccount:${google_service_account.otel_collector.email}"
}

resource "google_project_iam_member" "otel_trace_agent" {
  project = var.project_id
  role    = "roles/cloudtrace.agent"
  member  = "serviceAccount:${google_service_account.otel_collector.email}"
}

resource "google_project_iam_member" "otel_metric_writer" {
  project = var.project_id
  role    = "roles/monitoring.metricWriter"
  member  = "serviceAccount:${google_service_account.otel_collector.email}"
}

# ─────────────────────────────────────────────
# Log Sink SA → BigQuery 쓰기 권한
# ─────────────────────────────────────────────
resource "google_bigquery_dataset_iam_member" "sink_writer" {
  project    = var.project_id
  dataset_id = google_bigquery_dataset.otel_logs.dataset_id
  role       = "roles/bigquery.dataEditor"
  member     = google_logging_project_sink.otel_genai.writer_identity
}
```

### 10-8. outputs.tf

```hcl
output "otel_collector_url" {
  description = "OTel Collector Cloud Run URL (OTLP HTTP endpoint)"
  value       = google_cloud_run_v2_service.otel_collector.uri
}

output "otel_collector_sa" {
  description = "OTel Collector Service Account"
  value       = google_service_account.otel_collector.email
}

output "log_sink_name" {
  description = "Log Sink 이름"
  value       = google_logging_project_sink.otel_genai.name
}

output "log_sink_writer_identity" {
  description = "Log Sink SA"
  value       = google_logging_project_sink.otel_genai.writer_identity
}

output "bigquery_dataset" {
  description = "BigQuery 데이터셋"
  value       = google_bigquery_dataset.otel_logs.dataset_id
}

output "cloud_logging_query" {
  description = "Cloud Logging 쿼리 URL"
  value       = "https://console.cloud.google.com/logs/query;query=logName%3D%22projects%2F${var.project_id}%2Flogs%2Fotel-genai-traces%22?project=${var.project_id}"
}

output "claude_code_settings" {
  description = "Claude Code settings.json에 추가할 env 설정"
  value = jsonencode({
    "OTEL_EXPORTER_OTLP_ENDPOINT" = google_cloud_run_v2_service.otel_collector.uri
    "OTEL_EXPORTER_OTLP_PROTOCOL" = "http/protobuf"
    "OTEL_LOG_TOOL_DETAILS"       = "1"
  })
}
```

### 10-9. Terraform 실행

```bash
cd terraform/otel-collector/

terraform init
terraform plan -var-file=terraform.tfvars
terraform apply -var-file=terraform.tfvars

# 배포 후 OTel Collector URL 확인
terraform output otel_collector_url

# Claude Code 설정값 확인
terraform output claude_code_settings
```

---

## 11. 운영 및 트러블슈팅

### 11-1. 헬스체크

```bash
# Cloud Run 서비스 상태
gcloud run services describe otel-collector \
  --region=us-central1 \
  --format='value(status.conditions[0].status)'

# 최근 에러 로그
gcloud logging read \
  'resource.type="cloud_run_revision"
   AND resource.labels.service_name="otel-collector"
   AND severity>=WARNING' \
  --project=PROJECT_ID \
  --freshness=1h \
  --limit=20
```

### 11-2. 일반적인 문제 및 해결

| 증상 | 원인 | 해결 |
|------|------|------|
| Cloud Logging에 로그 없음 | Collector SA 권한 누락 | `roles/logging.logWriter` 부여 확인 |
| BigQuery에 테이블 없음 | Log Sink SA 권한 누락 | `roles/bigquery.dataEditor` 부여 확인 |
| BigQuery에 테이블 없음 | 아직 데이터 미도착 | 테스트 데이터 전송 후 수 분 대기 |
| Cloud Run 502 에러 | 메모리 부족 | `--memory=1Gi`로 증가 |
| Cloud Run cold start 지연 | min-instances=0 | `--min-instances=1`로 변경 |
| 데이터 누락 | batch timeout 중 인스턴스 종료 | timeout 줄이기 또는 min-instances 증가 |
| OTLP 전송 실패 (클라이언트) | 인증 문제 | `--allow-unauthenticated` 또는 IAM invoker 확인 |

### 11-3. 테스트 데이터 전송

```bash
# OTel Collector로 테스트 trace 전송
curl -X POST \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer $(gcloud auth print-identity-token)" \
  https://otel-collector-xxxxx-uc.a.run.app/v1/traces \
  -d '{
    "resourceSpans": [{
      "resource": {
        "attributes": [{
          "key": "service.name",
          "value": {"stringValue": "test-genai-app"}
        }]
      },
      "scopeSpans": [{
        "spans": [{
          "traceId": "5B8EFFF798038103D269B633813FC60C",
          "spanId": "EEE19B7EC3C1B174",
          "name": "test-llm-call",
          "kind": 3,
          "startTimeUnixNano": "'$(date +%s%N)'",
          "endTimeUnixNano": "'$(date +%s%N)'",
          "attributes": [
            {"key": "gen_ai.system", "value": {"stringValue": "anthropic"}},
            {"key": "gen_ai.request.model", "value": {"stringValue": "claude-sonnet-4-6"}},
            {"key": "gen_ai.usage.input_tokens", "value": {"intValue": "150"}},
            {"key": "gen_ai.usage.output_tokens", "value": {"intValue": "300"}}
          ]
        }]
      }]
    }]
  }'
```

전송 후 확인:

```bash
# 1. Cloud Logging에서 확인 (즉시)
gcloud logging read \
  'logName="projects/PROJECT_ID/logs/otel-genai-traces"' \
  --project=PROJECT_ID \
  --freshness=5m \
  --limit=5

# 2. BigQuery에서 확인 (10~15초 후)
bq query --use_legacy_sql=false \
  'SELECT timestamp, jsonPayload
   FROM `PROJECT_ID.vertex_ai_logs.otel_genai_traces`
   WHERE _PARTITIONTIME IS NULL
   ORDER BY timestamp DESC LIMIT 5'
```

### 11-4. 이미지 업데이트

```bash
# 새 버전 빌드 및 push
docker build -t us-central1-docker.pkg.dev/PROJECT_ID/otel/collector:v2 .
docker push us-central1-docker.pkg.dev/PROJECT_ID/otel/collector:v2

# Cloud Run 업데이트 (무중단 배포)
gcloud run deploy otel-collector \
  --image=us-central1-docker.pkg.dev/PROJECT_ID/otel/collector:v2 \
  --region=us-central1
```

### 11-5. 모니터링 대시보드 권장 항목

| 메트릭 | 소스 | 용도 |
|--------|------|------|
| Cloud Run request count | Cloud Monitoring | Collector로 들어오는 OTLP 요청 수 |
| Cloud Run latency | Cloud Monitoring | Collector 응답 지연시간 |
| Cloud Run instance count | Cloud Monitoring | 스케일링 상태 |
| Cloud Run memory utilization | Cloud Monitoring | 메모리 사용률 |
| Log Sink exported entries | Cloud Monitoring | BigQuery로 전송된 로그 수 |
| Log Sink export errors | Cloud Monitoring | BigQuery 전송 실패 수 |

---

## 참고 링크

- [OpenTelemetry Collector Contrib](https://github.com/open-telemetry/opentelemetry-collector-contrib)
- [Google Cloud Exporter](https://github.com/open-telemetry/opentelemetry-collector-contrib/tree/main/exporter/googlecloudexporter)
- [OpenLLMetry (Traceloop)](https://github.com/traceloop/openllmetry)
- [Cloud Run 배포](https://cloud.google.com/run/docs/deploying)
- [Cloud Logging Log Sink](https://cloud.google.com/logging/docs/export)
- [Terraform google_cloud_run_v2_service](https://registry.terraform.io/providers/hashicorp/google/latest/docs/resources/cloud_run_v2_service)
