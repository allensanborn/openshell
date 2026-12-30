# SPDX-License-Identifier: Apache-2.0

# The default sandbox image is a bare Ubuntu base with no curl. This adds it.
FROM nvcr.io/nvidia/base/ubuntu:24.04

RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates curl \
    && rm -rf /var/lib/apt/lists/*
