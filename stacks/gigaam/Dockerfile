# GigaAM v4 speech recognition on the CPU: cortiq (infosave2007/cmf, Apache-2.0) serving GigaAM v4 RNN-T (Sber, MIT)
# behind an OpenAI-compatible POST /v1/audio/transcriptions on port 8770.
# Design: docs/superpowers/specs/2026-11-29-gigaam-cpu-cortiq-design.md §3
#
# The binary is upstream's prebuilt Linux release, pinned by its SHA-256: release assets can be replaced, and so can
# the .sha256 published beside them. CORTIQ_VERSION is the release tag (v…); Renovate updates it and CORTIQ_SHA256
# together, and the image is tagged with the version without the v. The model is packed here from Sber's own
# checkpoint (ai-sage/GigaAM-v4) at a pinned commit, 8-bit (q8_2f); cortiq 0.9.21 packs it into exactly the file its
# author publishes (sha256 caf9653d…). A new GIGAAM_HF_COMMIT needs the six sums below updated. The base is Ubuntu
# 26.04 because upstream builds on GitHub's ubuntu-latest and the binary needs its glibc.
#
# Built by .github/workflows/gigaam-image.yml as ghcr.io/salekseev/gigaam-cortiq:<CORTIQ_VERSION without the v>.

ARG CORTIQ_VERSION=v0.9.22
ARG CORTIQ_SHA256=eeb05088511b9cc3be9dd826c2454a10b67c6a996c872e0dadc8f75c7f2017c3

FROM ubuntu:26.04@sha256:d66b366dac61b575bee2aef07e9c26e8070096fbe84a3d4d3eb0da069b5d76db AS build
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl \
 && rm -rf /var/lib/apt/lists/*
# Sber's checkpoint before the binary, so a cortiq bump keeps this ~490 MB layer cached.
ARG GIGAAM_HF_COMMIT=180301a192bb45bc2b2ca122e0d4aab24ffe7a96
WORKDIR /build/hf
RUN set -eu; \
    printf '%s\n' \
      '05bc09964ee47e29c1e926ef01d70978e3d686d102f1ca0324067bead88682ca  config.json' \
      '2c38690c38edbd9dfc2190f1a2dacdcfbea2a692078457fc145a6034c031840a  model.safetensors' \
      'fd8dfeba717992416d7f76689977c4ae9e9cc99737c1853ed625355b9f2bf692  vad.safetensors' \
      'a2668614c2e0f8385115b6676c10c4cc02eb105bec4b4982582c56838c4b1141  vad_config.json' \
      'f547bcb38e071694ef1ddb25d9d40c86b4ab88cd0b16ab9fd52f27dd52c48e39  e2e_tokenizer.model' \
      'dcbe2598d1b374065091832970593a06065d498a43fbb1787de73e180d0556bc  raw_tokenizer.model' \
      > SHA256SUMS; \
    for f in $(awk '{print $2}' SHA256SUMS); do \
      curl -fsSLo "$f" "https://huggingface.co/ai-sage/GigaAM-v4/resolve/${GIGAAM_HF_COMMIT}/$f"; \
    done; \
    sha256sum -c SHA256SUMS
ARG CORTIQ_VERSION
ARG CORTIQ_SHA256
WORKDIR /build
RUN set -eu; \
    curl -fsSLO "https://github.com/infosave2007/cmf/releases/download/${CORTIQ_VERSION}/cortiq-x86_64-unknown-linux-gnu.tar.gz"; \
    echo "${CORTIQ_SHA256}  cortiq-x86_64-unknown-linux-gnu.tar.gz" | sha256sum -c -; \
    tar --no-same-owner -xzf cortiq-x86_64-unknown-linux-gnu.tar.gz cortiq; \
    ./cortiq --version
RUN /build/cortiq convert --model /build/hf --output /build/gigaam-v4-rnnt.cmf --quant q8_2f \
 && sha256sum /build/gigaam-v4-rnnt.cmf

FROM ubuntu:26.04@sha256:d66b366dac61b575bee2aef07e9c26e8070096fbe84a3d4d3eb0da069b5d76db
RUN apt-get update \
 && apt-get install -y --no-install-recommends curl ffmpeg \
 && rm -rf /var/lib/apt/lists/* \
 && useradd --system --no-create-home --uid 10001 cortiq
COPY --from=build /build/cortiq /usr/local/bin/cortiq
COPY --from=build /build/gigaam-v4-rnnt.cmf /models/gigaam-v4-rnnt.cmf
ARG CORTIQ_VERSION
LABEL org.opencontainers.image.title="gigaam-cortiq" \
      org.opencontainers.image.description="GigaAM v4 speech recognition on the CPU with cortiq, behind an OpenAI-compatible /v1/audio/transcriptions" \
      org.opencontainers.image.source="https://github.com/salekseev/stacks" \
      org.opencontainers.image.version="${CORTIQ_VERSION}"
USER cortiq
EXPOSE 8770
ENTRYPOINT ["cortiq", "serve", "/models/gigaam-v4-rnnt.cmf", "--host", "0.0.0.0", "--port", "8770"]
