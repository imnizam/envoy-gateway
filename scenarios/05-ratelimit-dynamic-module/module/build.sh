#!/usr/bin/env bash
# Build the redis-ratelimit dynamic module image and push it to ECR.
#
# Usage: ./build.sh [tag]
#   ENVOY_VERSION  Envoy version the proxy runs (default v1.40.2; must match)
#   AWS_REGION     ECR region (default us-west-2)
#   IMAGE_REPO     full repo URI (default <account>.dkr.ecr.<region>.amazonaws.com/envoy-dynamic-modules/redis-ratelimit)
set -euo pipefail
cd "$(dirname "$0")"

ENVOY_VERSION="${ENVOY_VERSION:-v1.40.2}"
AWS_REGION="${AWS_REGION:-us-west-2}"
TAG="${1:-0.1.2-envoy-${ENVOY_VERSION}}"
ACCOUNT="$(aws sts get-caller-identity --query Account --output text)"
REGISTRY="${ACCOUNT}.dkr.ecr.${AWS_REGION}.amazonaws.com"
IMAGE_REPO="${IMAGE_REPO:-${REGISTRY}/envoy-dynamic-modules/redis-ratelimit}"

aws ecr describe-repositories --region "${AWS_REGION}" --repository-names "${IMAGE_REPO#*/}" >/dev/null 2>&1 \
  || aws ecr create-repository --region "${AWS_REGION}" --repository-name "${IMAGE_REPO#*/}" >/dev/null
aws ecr get-login-password --region "${AWS_REGION}" | docker login --username AWS --password-stdin "${REGISTRY}"

docker buildx build --platform linux/amd64 --build-arg ENVOY_VERSION="${ENVOY_VERSION}" \
  -t "${IMAGE_REPO}:${TAG}" --push .
echo "Pushed ${IMAGE_REPO}:${TAG}"
