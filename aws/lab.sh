#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# Git Bash on Windows: aws.exe needs C:/... paths, not /c/...
if command -v cygpath >/dev/null 2>&1; then
  root=$(cygpath -m "$root")
  TMPDIR=$(cygpath -m "${TMPDIR:-/tmp}"); export TMPDIR
  # Stop Git Bash rewriting args like /day16/... or /ecs/... into C:/Program Files/Git/...
  export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'
fi
# shellcheck source=scripts/lab_state.sh
source "$root/scripts/lab_state.sh"
export AWS_PAGER=''
region=${AWS_REGION:-us-east-1}
name=${LAB_NAME:?Set LAB_NAME to a unique day16- name.}
action=${1:-}
release=${2:-v1}
env_file=${ENV_FILE:-$root/.env}
external_key_arn=${AWS_LLM_SECRET_ARN:-}
key_input=''

[[ $name =~ ^day16-[a-z0-9][a-z0-9-]{0,23}$ ]] || { echo "Invalid LAB_NAME." >&2; exit 2; }
[[ $release =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,60}$ ]] || { echo "Invalid release tag." >&2; exit 2; }
[[ $region =~ ^[a-z0-9-]+$ ]] || { echo "Invalid AWS_REGION." >&2; exit 2; }

if [[ $action == deploy || $action == deploy-tf || $action == create-secret ]]; then
  settings=$(python3 "$root/app/read_key.py" "$env_file" --settings)
  read -r provider model <<< "$settings"
  if [[ $provider == openrouter && -z $external_key_arn ]]; then
    external_key_arn=${AWS_OPENROUTER_SECRET_ARN:-}
  fi
fi

aw() {
  aws --region "$region" "$@"
}

load_cli_state() {
  local account
  account=$(aw sts get-caller-identity --query Account --output text)
  [[ $account =~ ^[0-9]{12}$ ]] || { echo "Could not identify the AWS account." >&2; return 1; }
  load_lab_owner "$root/aws/.states/cli/$account/$region/$name.owner" "$action"
  parameter_root="/day16/$name/$owner"
}

stack_state() {
  local result
  if result=$(aw cloudformation describe-stacks --stack-name "$name" \
    --query "Stacks[0].Tags[?Key=='day16_owner'].Value | [0]" --output text 2>&1); then
    [[ $result == "$owner" ]] || { echo "Stack $name belongs to another lab run. Check LAB_NAME and the checkout." >&2; return 1; }
    printf 'present\n'
  elif [[ $result == *'(ValidationError)'* && $result == *"Stack with id $name does not exist"* ]]; then
    printf 'missing\n'
  else
    printf '%s\n' "$result" >&2
    return 1
  fi
}

stack_output() {
  aw cloudformation describe-stacks --stack-name "$name" \
    --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue | [0]" --output text
}

apply_stack() {
  local -a role_flags=()
  if [[ -n ${AWS_CLOUDFORMATION_ROLE_ARN:-} ]]; then
    role_flags=(--role-arn "$AWS_CLOUDFORMATION_ROLE_ARN")
  fi
  if [[ $# == 0 ]]; then
    aw cloudformation create-stack --stack-name "$name" --template-body "file://$root/aws/infra.yaml" \
      --capabilities CAPABILITY_IAM --tags "Key=course,Value=day16" "Key=day16_owner,Value=$owner" \
      "${role_flags[@]+"${role_flags[@]}"}" --parameters "ParameterKey=StudentCidr,ParameterValue=$student_cidr"
    aw cloudformation wait stack-create-complete --stack-name "$name"
    return
  fi
  aw cloudformation deploy --stack-name "$name" --template-file "$root/aws/infra.yaml" \
    --capabilities CAPABILITY_IAM --tags course=day16 "day16_owner=$owner" --no-fail-on-empty-changeset \
    "${role_flags[@]+"${role_flags[@]}"}" --parameter-overrides "StudentCidr=$student_cidr" "$@"
}

parameter_arn() {
  aw ssm describe-parameters --parameter-filters "Key=Name,Option=Equals,Values=$1" \
    --query 'Parameters[0].ARN' --output text
}

image_digest() {
  local repository=$1 registry current
  registry=${repository%%/*}
  current=$(aw ecr list-images --repository-name "$name" --filter tagStatus=TAGGED \
    --query "imageIds[?imageTag=='$release'].imageDigest | [0]" --output text) || return
  if [[ $current == None ]]; then
    aw ecr get-login-password | docker login --username AWS --password-stdin "$registry" >&2 || return
    docker buildx build --platform linux/amd64 --provenance=false --push \
      --tag "$repository:$release" "$root/app" >&2 || return
    current=$(aw ecr describe-images --repository-name "$name" --image-ids "imageTag=$release" \
      --query 'imageDetails[0].imageDigest' --output text) || return
  fi
  [[ $current =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "Could not determine ECR image digest." >&2; exit 1; }
  printf '%s\n' "$current"
}

runtime_key_arn() {
  if [[ -n $external_key_arn ]]; then
    printf '%s\n' "$external_key_arn"
    return
  fi

  local arn parameter="$parameter_root/llm-api-key/$provider"
  arn=$(parameter_arn "$parameter") || return
  if [[ $arn == None ]]; then
    umask 077
    key_input=$(mktemp)
    trap 'rm -f "$key_input"' EXIT
    python3 "$root/app/read_key.py" "$env_file" |
      python3 -c 'import json,sys; json.dump({"Name":sys.argv[1],"Value":sys.stdin.read(),"Type":"SecureString","Tags":[{"Key":"course","Value":"day16"}]}, sys.stdout)' \
        "$parameter" > "$key_input" || return
    aw ssm put-parameter --cli-input-json "file://$key_input" --output text >/dev/null || return
    arn=$(parameter_arn "$parameter") || return
  fi

  [[ $arn == arn:* ]] || { echo "Could not determine runtime key ARN." >&2; exit 1; }
  printf '%s\n' "$arn"
}

remove_lab_parameters() {
  local names
  local -a parameters
  names=$(aw ssm describe-parameters \
    --parameter-filters "Key=Name,Option=BeginsWith,Values=$parameter_root/llm-api-key/" \
    --query 'Parameters[].Name' --output text)
  if [[ -n $names && $names != None ]]; then
    read -r -a parameters <<< "$names"
    aw ssm delete-parameters --names "${parameters[@]}" >/dev/null
    names=$(aw ssm describe-parameters \
      --parameter-filters "Key=Name,Option=BeginsWith,Values=$parameter_root/llm-api-key/" \
      --query 'Parameters[].Name' --output text)
    [[ -z $names || $names == None ]] || { echo "Lab parameters are still listed. Retry cleanup." >&2; return 1; }
  fi
}

deploy() {
  local student_cidr repository digest key_arn key_store state
  student_cidr=${STUDENT_CIDR:?Set STUDENT_CIDR to your public IPv4 followed by /32.}

  load_cli_state
  state=$(stack_state)
  if [[ $state == missing ]]; then
    apply_stack
  fi
  repository=$(stack_output RepositoryUri)
  [[ $repository != None && -n $repository ]] || { echo "The lab stack has no ECR output. Check the CloudFormation stack events." >&2; return 1; }
  digest=$(image_digest "$repository")
  key_arn=$(runtime_key_arn)
  key_store=ssm
  if [[ $key_arn == arn:*:secretsmanager:* ]]; then
    key_store=secretsmanager
  fi

  apply_stack "ImageDigest=$digest" "KeyStore=$key_store" "KeyArn=$key_arn" \
    "Release=$release" "LlmProvider=$provider" "LlmModel=$model"
  aw ecs wait services-stable --cluster "$name" --services chatbot
  printf 'Deployed %s (%s). Run aws/lab.sh endpoint to get the task URL.\n' "$release" "$digest"
}

terraform_lab() {
  local account state repository digest key_arn lineage
  account=$(aw sts get-caller-identity --query Account --output text)
  [[ $account =~ ^[0-9]{12}$ ]] || { echo "Could not identify the AWS account." >&2; return 1; }
  state="$root/aws/terraform/.states/$account/$region/$name.tfstate"

  export TF_VAR_region="$region" TF_VAR_lab_name="$name"
  export TF_VAR_llm_provider="${provider:-openai}" TF_VAR_llm_model="${model:-gpt-4.1-mini}"
  if [[ $action == destroy-tf && ! -f $state ]]; then
    echo "No Terraform state for this AWS lab. Check the original checkout, account, Region and LAB_NAME." >&2
    return 1
  fi

  mkdir -p "$(dirname "$state")"
  terraform -chdir="$root/aws/terraform" init -input=false -no-color
  if [[ $action == destroy-tf ]]; then
    lineage=$(jq -er '.lineage | strings | select(test("^[0-9a-f-]{36}$"))' "$state")
    parameter_root="/day16/terraform/$name/$lineage"
    export TF_VAR_student_cidr=127.0.0.1/32 TF_VAR_deployment=null
    terraform -chdir="$root/aws/terraform" destroy -state="$state" -auto-approve -input=false -no-color
    remove_lab_parameters
    printf 'cleanup_ok lab=%s\n' "$name"
    return
  fi

  export TF_VAR_student_cidr="${STUDENT_CIDR:-}"
  if [[ -z $TF_VAR_student_cidr ]]; then
    local public_ip
    public_ip=$(curl -4fsS --max-time 10 https://checkip.amazonaws.com)
    export TF_VAR_student_cidr="$public_ip/32"
  fi

  if [[ ! -s $state ]] ||
    ! repository=$(terraform -chdir="$root/aws/terraform" output -state="$state" -json repository_url 2>/dev/null | jq -er 'strings | select(length>0)'); then
    if [[ -z $external_key_arn ]]; then
      python3 "$root/app/read_key.py" "$env_file" >/dev/null
    fi
    TF_VAR_deployment=null terraform -chdir="$root/aws/terraform" apply \
      -state="$state" -auto-approve -input=false -no-color
    repository=$(terraform -chdir="$root/aws/terraform" output -state="$state" -raw repository_url)
  fi
  digest=$(image_digest "$repository")
  lineage=$(jq -er '.lineage | strings | select(test("^[0-9a-f-]{36}$"))' "$state")
  parameter_root="/day16/terraform/$name/$lineage"
  key_arn=$(runtime_key_arn)
  TF_VAR_deployment=$(jq -nc --arg digest "$digest" --arg key "$key_arn" --arg release "$release" \
    '{image_digest:$digest,key_arn:$key,release:$release}')
  export TF_VAR_deployment
  terraform -chdir="$root/aws/terraform" apply -state="$state" -auto-approve -input=false -no-color
  printf 'Deployed %s (%s). Run aws/lab.sh endpoint to get the task URL.\n' "$release" "$digest"
}

endpoint() {
  local definition task_ids eni ip
  local -a tasks
  definition=$(aw ecs describe-services --cluster "$name" --services chatbot \
    --query 'services[0].taskDefinition' --output text)
  task_ids=$(aw ecs list-tasks --cluster "$name" --service-name chatbot --desired-status RUNNING \
    --query taskArns --output text)
  [[ -n $task_ids && $task_ids != None ]] || { echo "No running chatbot task." >&2; exit 1; }
  read -r -a tasks <<< "$task_ids"
  eni=$(aw ecs describe-tasks --cluster "$name" --tasks "${tasks[@]}" \
    --query "tasks[?taskDefinitionArn=='$definition' && healthStatus=='HEALTHY'].attachments[].details[?name=='networkInterfaceId'].value | [0][0]" --output text)
  [[ $eni != None ]] || { echo "No healthy task for the current task definition yet." >&2; exit 1; }
  ip=$(aw ec2 describe-network-interfaces --network-interface-ids "$eni" \
    --query 'NetworkInterfaces[0].Association.PublicIp' --output text)
  [[ $ip != None ]] || { echo "No public IPv4 assigned to the task." >&2; exit 1; }
  printf 'http://%s:8080\n' "$ip"
}

case "$action" in
  deploy) deploy ;;
  deploy-tf|destroy-tf) terraform_lab ;;
  create-secret)
    umask 077
    key_input=$(mktemp)
    trap 'rm -f "$key_input"' EXIT
    python3 "$root/app/read_key.py" "$env_file" > "$key_input"
    aw secretsmanager create-secret --name "day16/$name/llm-api-key/$provider" \
      --secret-string "file://$key_input" --tags Key=course,Value=day16 --query ARN --output text
    ;;
  endpoint) endpoint ;;
  verify)
    url=$(endpoint)
    DAY16_SERVICE_URL="$url" python3 "$root/app/smoke.py"
    ;;
  logs) aw logs tail "/ecs/$name" --since 30m ;;
  destroy)
    load_cli_state
    state=$(stack_state)
    if [[ $state == present ]]; then
      aw cloudformation delete-stack --stack-name "$name"
      aw cloudformation wait stack-delete-complete --stack-name "$name"
    fi
    remove_lab_parameters
    printf 'cleanup_ok lab=%s\n' "$name"
    ;;
  *) echo "Usage: aws/lab.sh {deploy [release]|deploy-tf [release]|destroy-tf|create-secret|endpoint|verify|logs|destroy}" >&2; exit 2 ;;
esac
