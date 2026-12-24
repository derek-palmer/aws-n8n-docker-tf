#!/usr/bin/env bash
# Tests for the repo scripts. Uses a fake `aws`, so nothing touches a real account.
# Usage: bash tests/run.sh   (needs bash, jq, awk and timeout from coreutils)
set -uo pipefail
for tool in jq awk timeout; do
  command -v "${tool}" >/dev/null || { echo "tests need ${tool}, which is not installed." >&2; exit 2; }
done

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
export PATH="${ROOT}/tests/fakes:${PATH}"
export AWS_ACCESS_KEY_ID=fake AWS_SECRET_ACCESS_KEY=fake AWS_REGION=us-east-1
FAILED=0

check() { # check <description> <command...>
  local name="$1"; shift
  if "$@"; then echo "ok    ${name}"; else echo "FAIL  ${name}"; FAILED=1; fi
}
called()     { grep -q -- "$1" "${FAKE_AWS_DIR}/calls"; }
not_called() { ! called "$1"; }
said()       { grep -q -- "$1" "${WORK}/out"; }
not_said()   { ! said "$1"; }
failed()     { [[ "${STATUS}" -eq 1 ]]; } # error() exits 1; a crash or timeout does not

# teardown <scenario>: runs teardown.sh for env=test. See tests/fakes/aws.
teardown() {
  export FAKE_AWS_SCENARIO="$1" FAKE_AWS_DIR="${WORK}/$1" FAKE_AWS_ENV=test
  mkdir -p "${FAKE_AWS_DIR}"; : > "${FAKE_AWS_DIR}/calls"
  printf 'test\ny\n' | timeout 10 bash "${ROOT}/scripts/teardown.sh" --env test > "${WORK}/out" 2>&1
  STATUS=$?
  check "$1: makes no unexpected AWS call" not_called UNEXPECTED
  check "$1: deletes the SSM parameters" called "ssm delete-parameters .*--names /n8n/test/N8N_HOST /n8n/test/N8N_PORT"
}

teardown last-env
check "last env: succeeds"                      test "${STATUS}" -eq 0
check "last env: deletes the state"             called "s3api delete-objects"
check "last env: deletes the image repository"  called "ecr delete-repository --repository-name n8n --force"
check "last env: deletes the lock table"        called "dynamodb delete-table --table-name n8n-tf-locks"
check "last env: deletes the bucket last"       test "$(tail -n1 "${FAKE_AWS_DIR}/calls" )" = "s3 rb s3://n8n-tf-state-123456789012"

teardown other-env
check "other env remains: succeeds"             test "${STATUS}" -eq 0
check "other env remains: keeps the repository" not_called "ecr delete-repository"
check "other env remains: keeps the lock table" not_called "dynamodb delete-table"
check "other env remains: keeps the bucket"     not_called "s3 rb"

teardown bucket-forbidden
check "unreadable bucket: fails"                failed
check "unreadable bucket: shows the AWS error"  said "403"
check "unreadable bucket: keeps the repository" not_called "ecr delete-repository"
check "unreadable bucket: keeps the lock table" not_called "dynamodb delete-table"

teardown bucket-missing
check "missing bucket: succeeds"                test "${STATUS}" -eq 0
check "missing bucket: keeps the repository"    not_called "ecr delete-repository"
check "missing bucket: keeps the lock table"    not_called "dynamodb delete-table"

teardown list-fails
check "listing fails: fails"                    failed
check "listing fails: shows the reason"         said "Could not list the state"
check "listing fails: claims no deletion"       not_said "Deleted state"
check "listing fails: keeps the repository"     not_called "ecr delete-repository"

teardown delete-errors
check "object can't be deleted: fails, no endless loop" failed
check "object can't be deleted: shows the reason"       said "AccessDenied"
check "object can't be deleted: claims no deletion"     not_said "Deleted state"
check "object can't be deleted: keeps the repository"   not_called "ecr delete-repository"

# --- buildspec: each env gets its own image tag -------------------------------
image_tag() {
  # shellcheck disable=SC2016
  ENV="$1" CODEBUILD_RESOLVED_SOURCE_VERSION=0123456789abcdef \
    sh -c "$(sed -n 's/^ *- \(IMAGE_TAG=.*\)$/\1/p' "${ROOT}/buildspec.yml")"'; echo "$IMAGE_TAG"'
}
check "image tag: prod" test "$(image_tag prod)" = "prod-0123456"
check "image tag: test" test "$(image_tag test)" = "test-0123456"

check "image tag: no tag shared by all envs" test "$(grep -c "ECR_REPO_URL:latest" "${ROOT}/buildspec.yml")" -eq 0

# --- bootstrap: a re-run keeps the pinned n8n version -------------------------
bootstrap() { # bootstrap <terraform.tfvars contents>
  export FAKE_AWS_SCENARIO=bootstrap FAKE_AWS_DIR="${WORK}/bootstrap" FAKE_AWS_ENV=prod
  rm -rf "${FAKE_AWS_DIR}"; mkdir -p "${FAKE_AWS_DIR}/infra/terraform/envs/prod"
  cp -R "${ROOT}/scripts" "${FAKE_AWS_DIR}/"
  TFVARS="${FAKE_AWS_DIR}/infra/terraform/envs/prod/terraform.tfvars"
  [[ -z "$1" ]] || printf '%s\n' "$1" > "${TFVARS}"
  # host, protocol, port, key, pg user, pg db, pg password, hub user, hub token, repo, branch, arn
  (cd "${FAKE_AWS_DIR}" && printf 'n8n.example.com\n\n\n\n\n\n\n\n\nme/repo\n\narn:fake\n' \
    | timeout 10 bash scripts/bootstrap.sh --env prod) > "${WORK}/out" 2>&1
  STATUS=$?
  check "bootstrap: makes no unexpected AWS call" not_called UNEXPECTED
}

bootstrap 'n8n_upstream_ref = "n8nio/n8n:1.2.3"
instance_ami_id  = "ami-123"'
check "bootstrap re-run: succeeds"          test "${STATUS}" -eq 0
check "bootstrap re-run: keeps the version" grep -Eq '^n8n_upstream_ref *= "n8nio/n8n:1\.2\.3"$' "${TFVARS}"
check "bootstrap re-run: keeps the AMI"     grep -Eq '^instance_ami_id *= "ami-123"$' "${TFVARS}"

bootstrap ''
check "first bootstrap: succeeds"           test "${STATUS}" -eq 0
check "first bootstrap: sets no version"    test "$(grep -c '^n8n_upstream_ref' "${TFVARS}")" -eq 0

exit "${FAILED}"
