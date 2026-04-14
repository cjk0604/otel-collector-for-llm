# OTel Collector on GCP Cloud Run

OpenTelemetry Collector를 Cloud Run에 배포하여 GenAI 애플리케이션의 트레이스, 로그, 메트릭을 실시간으로 수집하고 BigQuery에서 분석하는 인프라 구성입니다.

## 아키텍처

```
  ┌──────────────────┐    ┌──────────────────┐
  │ GenAI App        │    │ Claude Code      │
  │ + OpenLLMetry    │    │ + 내장 OTel      │
  └────────┬─────────┘    └────────┬─────────┘
           │ OTLP/HTTP             │ OTLP/HTTP
           └───────────┬───────────┘
                       ▼
          ┌─────────────────────────┐
          │  OTel Collector         │  Cloud Run
          │  (contrib image)        │  Port: 4318
          │                         │
          │  receiver:  otlp/http   │
          │  processor: batch       │
          │  exporter:  googlecloud │
          └────────────┬────────────┘
                       │
          ┌────────────┼────────────────┐
          ▼            ▼                ▼
  ┌──────────────┐ ┌──────────┐ ┌──────────────┐
  │ Cloud        │ │ Cloud    │ │ Cloud        │
  │ Logging      │ │ Trace    │ │ Monitoring   │
  └──────┬───────┘ └──────────┘ └──────────────┘
         │ Log Sink (Streaming Insert)
         ▼
  ┌──────────────┐
  │ BigQuery     │
  │ (파티션 테이블) │
  └──────────────┘
```

### 데이터 흐름 지연시간

| 구간 | 지연 | 방식 |
|------|------|------|
| App → OTel Collector | 즉시 | OTLP HTTP |
| Collector 내부 버퍼링 | 최대 5초 | batch processor |
| Collector → Cloud Logging | 즉시 | Cloud Logging API |
| Cloud Logging → BigQuery | 수 초 | Streaming Insert |
| **전체 end-to-end** | **~10-15초** | **실시간** |

## 프로젝트 구조

```
otel-collector/
├── README.md
├── .gitignore
├── collector/                         # OTel Collector 이미지 빌드
│   ├── Dockerfile
│   └── otel-collector-config.yaml
├── terraform/                         # 인프라 프로비저닝
│   ├── main.tf                        # provider, backend
│   ├── variables.tf                   # 변수 정의
│   ├── terraform.tfvars.example       # 변수 값 예시
│   ├── cloud_run.tf                   # API 활성화, SA, Cloud Run
│   ├── log_sink.tf                    # BigQuery 데이터셋, Log Sink
│   ├── iam.tf                         # IAM 권한
│   └── outputs.tf                     # 출력값
└── docs/
    └── otel-collector-cloudrun-guide.md  # 상세 구성 가이드
```

## 사전 요구사항

- [Terraform](https://developer.hashicorp.com/terraform/install) >= 1.5.0
- [gcloud CLI](https://cloud.google.com/sdk/docs/install)
- Docker (또는 Cloud Build)
- GCP 프로젝트 및 적절한 권한 (Owner 또는 Editor)

## 빠른 시작

### 1. Docker 이미지 빌드 및 Push

```bash
# Artifact Registry 저장소 생성
gcloud artifacts repositories create otel \
  --repository-format=docker \
  --location=us-central1 \
  --description="OpenTelemetry Collector images"

# collector config에서 PROJECT_ID 변경
sed -i 's/PROJECT_ID/your-project-id/g' collector/otel-collector-config.yaml

# 이미지 빌드 및 Push (Cloud Build 사용)
cd collector/
gcloud builds submit \
  --tag=us-central1-docker.pkg.dev/YOUR_PROJECT_ID/otel/collector:v1 \
  .
```

또는 로컬 Docker를 사용할 경우:

```bash
gcloud auth configure-docker us-central1-docker.pkg.dev

docker build -t us-central1-docker.pkg.dev/YOUR_PROJECT_ID/otel/collector:v1 .
docker push us-central1-docker.pkg.dev/YOUR_PROJECT_ID/otel/collector:v1
```

### 2. Terraform으로 인프라 배포

```bash
cd terraform/

# tfvars 파일 생성
cp terraform.tfvars.example terraform.tfvars
# terraform.tfvars에서 project_id, otel_collector_image 등 수정

# 배포
terraform init
terraform plan
terraform apply
```

### 3. 배포 확인

```bash
# OTel Collector URL 확인
terraform output otel_collector_url

# 테스트 trace 전송
curl -X POST \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer $(gcloud auth print-identity-token)" \
  $(terraform output -raw otel_collector_url)/v1/traces \
  -d '{
    "resourceSpans": [{
      "resource": {
        "attributes": [{
          "key": "service.name",
          "value": {"stringValue": "test-app"}
        }]
      },
      "scopeSpans": [{
        "spans": [{
          "traceId": "5B8EFFF798038103D269B633813FC60C",
          "spanId": "EEE19B7EC3C1B174",
          "name": "test-span",
          "kind": 3,
          "startTimeUnixNano": "'$(date +%s%N)'",
          "endTimeUnixNano": "'$(date +%s%N)'"
        }]
      }]
    }]
  }'
```

## 데이터 소스 연결

### GenAI 애플리케이션 (OpenLLMetry)

```bash
pip install traceloop-sdk opentelemetry-instrumentation-anthropic opentelemetry-instrumentation-vertexai
```

```python
from traceloop.sdk import Traceloop

Traceloop.init(
    app_name="my-genai-app",
    exporter_endpoint="https://otel-collector-xxxxx-uc.a.run.app",  # terraform output 참조
)
```

### Claude Code

`~/.claude/settings.json`에 추가:

```json
{
  "env": {
    "OTEL_EXPORTER_OTLP_ENDPOINT": "https://otel-collector-xxxxx-uc.a.run.app",
    "OTEL_EXPORTER_OTLP_PROTOCOL": "http/protobuf",
    "OTEL_LOG_TOOL_DETAILS": "1"
  }
}
```

> `terraform output claude_code_settings`로 설정값을 바로 확인할 수 있습니다.

## Terraform 리소스 요약

| 리소스 | 설명 |
|--------|------|
| `google_project_service` | 필수 GCP API 6개 활성화 |
| `google_service_account` | OTel Collector 전용 SA |
| `google_cloud_run_v2_service` | OTel Collector Cloud Run 서비스 |
| `google_bigquery_dataset` | 트레이스 저장용 BigQuery 데이터셋 (90일 TTL) |
| `google_logging_project_sink` | Cloud Logging → BigQuery Log Sink |
| `google_project_iam_member` | Logging, Trace, Monitoring 쓰기 권한 |
| `google_bigquery_dataset_iam_member` | Log Sink SA의 BigQuery 쓰기 권한 |

## 주요 설정 커스터마이징

### Cloud Run 스케일링

[terraform/variables.tf](terraform/variables.tf)에서 조정:

| 변수 | 기본값 | 설명 |
|------|--------|------|
| `min_instances` | `1` | Cold start 방지 (0으로 설정 시 비용 절감, 지연 증가) |
| `max_instances` | `5` | 트래픽 증가 시 최대 스케일 |

### Batch Processor 튜닝

[collector/otel-collector-config.yaml](collector/otel-collector-config.yaml)에서 조정:

| 시나리오 | timeout | send_batch_size | 특징 |
|----------|---------|-----------------|------|
| 실시간 중시 | `1s` | `50` | 지연 최소화, API 호출 증가 |
| **기본 (권장)** | **`5s`** | **`100`** | **실시간과 비용의 균형** |
| 비용 중시 | `10s` | `500` | API 호출 최소화, 지연 증가 |

### 인증 방식

기본값은 IAM 인증(`--no-allow-unauthenticated`)입니다. 변경하려면 [cloud_run.tf](terraform/cloud_run.tf)를 수정하세요.

| 방식 | 적합한 환경 |
|------|-------------|
| IAM 인증 (기본) | 프로덕션 |
| 비인증 (`--allow-unauthenticated`) | 개발/테스트 |
| VPC Ingress 제한 (`--ingress=internal`) | VPC 내부 전용 |

## BigQuery 분석 쿼리 예시

```sql
-- 최근 1시간 트레이스 조회
SELECT timestamp, jsonPayload
FROM `PROJECT_ID.vertex_ai_logs.otel_genai_traces`
WHERE _PARTITIONTIME >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 1 HOUR)
   OR _PARTITIONTIME IS NULL
ORDER BY timestamp DESC
LIMIT 100;

-- 모델별 호출 통계 (최근 7일)
SELECT
  DATE(timestamp) AS date,
  JSON_VALUE(jsonPayload, '$.attributes.gen_ai.request.model') AS model,
  COUNT(*) AS call_count,
  AVG(CAST(JSON_VALUE(jsonPayload, '$.attributes.gen_ai.usage.input_tokens') AS INT64)) AS avg_input_tokens,
  AVG(CAST(JSON_VALUE(jsonPayload, '$.attributes.gen_ai.usage.output_tokens') AS INT64)) AS avg_output_tokens
FROM `PROJECT_ID.vertex_ai_logs.otel_genai_traces`
WHERE _PARTITIONTIME >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 7 DAY)
GROUP BY date, model
ORDER BY date DESC, call_count DESC;
```

> 더 많은 쿼리 예시는 [상세 가이드](docs/otel-collector-cloudrun-guide.md#9-bigquery-분석-쿼리)를 참고하세요.

## 트러블슈팅

| 증상 | 원인 | 해결 |
|------|------|------|
| Cloud Logging에 로그 없음 | SA 권한 누락 | `roles/logging.logWriter` 확인 |
| BigQuery에 테이블 없음 | Log Sink SA 권한 누락 | `roles/bigquery.dataEditor` 확인 |
| Cloud Run 502 에러 | 메모리 부족 | `cloud_run.tf`에서 memory를 `1Gi`로 증가 |
| Cold start 지연 | `min_instances=0` | `terraform.tfvars`에서 `min_instances=1`로 변경 |
| OTLP 전송 실패 | 인증 문제 | 호출 측 SA에 `roles/run.invoker` 부여 |

## 리소스 정리

```bash
cd terraform/
terraform destroy
```

## 참고 자료

- [상세 구성 가이드](docs/otel-collector-cloudrun-guide.md) - 단계별 상세 설명, 운영 가이드 포함
- [OpenTelemetry Collector Contrib](https://github.com/open-telemetry/opentelemetry-collector-contrib)
- [Google Cloud Exporter](https://github.com/open-telemetry/opentelemetry-collector-contrib/tree/main/exporter/googlecloudexporter)
- [OpenLLMetry (Traceloop)](https://github.com/traceloop/openllmetry)
- [Cloud Run Docs](https://cloud.google.com/run/docs/deploying)
- [Cloud Logging Log Sink](https://cloud.google.com/logging/docs/export)
