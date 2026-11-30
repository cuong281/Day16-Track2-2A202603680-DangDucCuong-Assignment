# Báo cáo Day 16 · Triển khai chatbot trên cloud

## Lượt chạy

| Trường | Giá trị |
| --- | --- |
| Cloud và cách triển khai | AWS · CLI (CloudFormation qua `aws/lab.sh`), ECR + ECS Fargate + CloudWatch |
| Tên lab và Region | `day16-2a202603680` · `ap-southeast-1` (Singapore) |
| Release, provider và model | `v1` · `gemini` · `gemini-3.1-flash-lite` |
| Image digest | `sha256:1cd655a12155c7f80311e845569948aaccad12f8515281d8ebbd289859b56ca0` |

## Deploy và kiểm chứng API

Lệnh deploy: `./aws/lab.sh deploy v1`

```text
Successfully created/updated stack - day16-2a202603680
Deployed v1 (sha256:1cd655a12155c7f80311e845569948aaccad12f8515281d8ebbd289859b56ca0). Run aws/lab.sh endpoint to get the task URL.
```

Dịch vụ chạy trên ECS Fargate: cluster `day16-2a202603680` có 1 service, 1 task running và 0 EC2 instance.

![ECS cluster](ecs-cluster.png)

Image `v1` trên ECR có digest trùng với dòng `Deployed`. Mục "Last pulled at" cho thấy ECS đã kéo đúng image này về chạy.

![ECR image](ecr-image.png)

Lệnh kiểm chứng: `./aws/lab.sh verify`. Lệnh này gọi `/healthz`, `/version` và `/chat`. Phần `reply` dưới đây được rút gọn.

```text
DAY16_SMOKE {"status": "ok", "version": "v1", "model": "gemini-3.1-flash-lite", "provider": "gemini", "request_id": "bc775e511928414cab076bff3a80f154", "reply": "Để triển khai chatbot trên cloud theo ghi chú Day 16, các bước cơ bản bao gồm:\n\n1.  **Chuẩn bị môi trường:** ... 2.  **Cấu hình Secret:** ... 3.  **Deploy mã nguồn:** ... 4.  **Thiết lập kết nối:** ... 5.  **Kiểm tra và giám sát:** ..."}
```

- Health: `status: ok`.
- Release, provider và model đúng cấu hình: `v1`, `gemini`, `gemini-3.1-flash-lite`.
- `/chat` trả câu trả lời thật từ model.
- `request_id`: `bc775e511928414cab076bff3a80f154`.

## Đối chiếu log

Lệnh: `./aws/lab.sh logs`, đọc log group CloudWatch `/ecs/day16-2a202603680`.

```text
2026-11-30T09:37:37.493000+00:00 ecs/chatbot/d34eccd765cd46cc96cb8e26286804c0 INFO:     chat_ok request_id=bc775e511928414cab076bff3a80f154 version=v1 latency_ms=5835 tool_calls=1
```

| Trường | Response `/chat` | Log CloudWatch |
| --- | --- | --- |
| `request_id` | `bc775e511928414cab076bff3a80f154` | `bc775e511928414cab076bff3a80f154` |
| Release | `v1` | `version=v1` |
| Tool calls | — | `tool_calls=1` |
| Latency | — | `latency_ms=5835` |

Dòng log có cùng `request_id` với response. Nghĩa là request gửi từ máy học viên đã được xử lý bởi container `v1` trên ECS Fargate. Model gọi tool 1 lần trước khi trả lời.

## Danh tính, đường request và secret

**Danh tính deploy.** Người deploy là IAM user `day16-lab`, thuộc group có `AdministratorAccess`, dùng access key qua AWS CLI profile `day16-sandbox`. Danh tính này gọi CloudFormation để tạo stack (VPC, IAM role, ECR, ECS, CloudWatch). Nó cũng push image lên ECR bằng token từ `ecr get-login-password` và ghi key LLM vào SSM Parameter Store.

**Danh tính runtime.** Task chạy bằng ECS task execution role do stack tạo. Role này chỉ có quyền tối thiểu:

- `ecr:GetAuthorizationToken`, với `Resource: '*'` vì action này không hỗ trợ giới hạn theo resource.
- Kéo image từ đúng ECR repository của stack.
- Ghi log vào đúng log group của stack.
- `ssm:GetParameters` trên đúng ARN của parameter chứa key.

Container không có task role, vì mã chatbot không gọi dịch vụ AWS nào mà chỉ gọi provider LLM qua HTTPS. Danh tính deploy có quyền rộng và chỉ dùng lúc triển khai. Danh tính runtime có quyền hẹp và chỉ dùng khi task chạy.

**Đường request.** Máy học viên gửi HTTP tới IP public của task Fargate trên cổng 8080. Chi tiết:

- Task nằm trong public subnet của VPC lab (2 subnet ở 2 AZ), có `AssignPublicIp: ENABLED`. Route table có đường ra Internet Gateway.
- Security group chỉ cho TCP 8080 vào từ IPv4 `/32` của học viên (`StudentCidr`), và chỉ cho HTTPS ra ngoài.
- Container FastAPI/uvicorn nhận request rồi gọi Gemini API qua HTTPS outbound. Container ghi stdout ra CloudWatch qua driver `awslogs`.
- ECS kiểm tra sức khoẻ container bằng `/healthz`.

**Secret.** Script đọc `LLM_API_KEY` từ `.env` trên máy học viên và ghi vào SSM Parameter Store dạng `SecureString`. Tên parameter có dạng `/day16/<lab>/<owner>/llm-api-key/gemini`. Task definition tham chiếu ARN này trong trường `Secrets` (`{Name: LLM_API_KEY, ValueFrom: <ARN>}`). Khi task khởi động, ECS dùng execution role đọc giá trị và inject vào biến môi trường `LLM_API_KEY` của container. Key không nằm trong image, không nằm trong template và không có trong log.

## Dọn tài nguyên

Lệnh: `./aws/lab.sh destroy`, chạy từ cùng checkout, cùng `LAB_NAME=day16-2a202603680` và Region `ap-southeast-1`.

```text
cleanup_ok lab=day16-2a202603680
```

Sau khi dọn, tôi kiểm tra lại bằng AWS CLI:

- Stack CloudFormation `day16-2a202603680`: không còn (`does not exist`).
- ECR repository `day16-2a202603680`: không còn.
- Log group `/ecs/day16-2a202603680`: không còn.
- SSM parameter `/day16/...`: không còn. Đã xoá cả parameter `gemini` lẫn `openrouter` của lần thử trước.
- VPC của stack: không còn.
- ECS cluster: ở trạng thái `INACTIVE`. Đây là bản ghi AWS giữ lại sau khi xoá, không phát sinh chi phí.

## Phần tự chọn hoặc lỗi còn gặp

Không làm L4 (`v1 → v2 → v1`).

Các lỗi gặp trong lượt chạy và cách xử lý:

1. **AWS CLI trên Git Bash (Windows) không đọc được đường dẫn kiểu `/c/...`.**
   - Lỗi: `Unable to load paramfile file:///c/VinUni_Lab/.../aws/infra.yaml: No such file or directory`.
   - Nguyên nhân: `aws.exe` là chương trình Windows nên chỉ hiểu `C:/...`.
   - Xử lý: thêm vào đầu `aws/lab.sh` đoạn dùng `cygpath -m` để đổi đường dẫn repo và `TMPDIR` khi chạy trên Git Bash. Trên Linux và macOS script không đổi hành vi.
2. **Git Bash tự đổi tham số bắt đầu bằng `/` thành đường dẫn Windows.**
   - Lỗi: `PutParameter ... Parameter name must be a fully qualified name`.
   - Nguyên nhân: tên `/day16/...` bị đổi thành `C:/Program Files/Git/day16/...`.
   - Xử lý: đặt `MSYS_NO_PATHCONV=1` trong cùng đoạn trên. Chạy lại deploy thì stack và image đã có được dùng lại.
3. **`verify` báo `URLError` (timeout).**
   - Nguyên nhân: mạng của học viên luân phiên giữa 2 IP public, trong khi security group chỉ cho phép IP `/32` lúc deploy.
   - Xử lý: cập nhật `STUDENT_CIDR` và deploy lại. Sau đó thêm một rule ingress TCP 8080 cho IP thứ hai vào security group của stack bằng `aws ec2 authorize-security-group-ingress`. Rule này bị xoá cùng stack khi destroy.
4. **`verify` báo `502` với OpenRouter.**
   - Log CloudWatch: `chat_failed request_id=5132c825c5ad41e9811559789bbfe431 error_type=PaymentRequiredResponseError`. Tài khoản OpenRouter không có credit.
   - Xử lý: đổi `.env` sang `gemini` / `gemini-3.1-flash-lite` rồi deploy lại `v1`. Image giữ nguyên digest. Script tạo SSM parameter mới cho provider `gemini` và thay task.
