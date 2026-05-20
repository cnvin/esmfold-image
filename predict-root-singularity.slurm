#!/bin/bash

#SBATCH -J esmfold_root_pred
#SBATCH -p hgx
#SBATCH -N 1
#SBATCH -c 8
#SBATCH --gres=gpu:1
#SBATCH --mem=96G
#SBATCH --output=esmfold.%j.out
#SBATCH --error=esmfold.%j.err
#SBATCH --export=ALL

set -euo pipefail

# -----------------------------
# User-configurable parameters
# -----------------------------

# Path to your SIF of the ROOT image (devel or runtime)
WORKDIR="${SLURM_SUBMIT_DIR:-$PWD}"
IMAGE="${IMAGE:-${WORKDIR}/esmfold-image-latest.sif}"

# Input FASTA on the host (default to repo example)
INPUT_FASTA="${INPUT_FASTA:-${WORKDIR}/example/input/SWL.fasta}"

# Output directory on the host
OUT_DIR="${OUT_DIR:-${WORKDIR}/example/output/SWL}" 

# If using a runtime image (no weights inside), set this to your checkpoints folder on host
# e.g. /path/to/checkpoints containing esmfold_3B_v1.pt, esm2_t36_3B_UR50D.pt, esm2_t36_3B_UR50D-contact-regression.pt
CHECKPOINTS_HOST="${CHECKPOINTS_HOST:-}"

# ESMFold knobs (tune for memory/speed)
NUM_RECYCLES="${NUM_RECYCLES:-4}"
MAX_TOKENS_PER_BATCH="${MAX_TOKENS_PER_BATCH:-1024}"
CHUNK_SIZE="${CHUNK_SIZE:-64}"
CPU_ONLY="${CPU_ONLY:-}"          # set to 1 to run on CPU
CPU_OFFLOAD="${CPU_OFFLOAD:-}"     # set to 1 to enable CPU offload

# -----------------------------
# Environment and checks
# -----------------------------

mkdir -p "${OUT_DIR}"

module purge || true
module load singularity/4.0.0 || module load singularity/3.11.5 || module load apptainer || true
module load squashfs-tools/4.6.1 || module load squashfs-tools || true

# Writable caches for Singularity/Apptainer
export SINGULARITY_CACHEDIR="${WORKDIR}/.singularity/cache"
export APPTAINER_CACHEDIR="${SINGULARITY_CACHEDIR}"
export SINGULARITY_TMPDIR="${WORKDIR}/.singularity/tmp"
export APPTAINER_TMPDIR="${SINGULARITY_TMPDIR}"
mkdir -p "${SINGULARITY_CACHEDIR}" "${SINGULARITY_TMPDIR}"

if [ ! -f "${IMAGE}" ]; then
  echo "[ERROR] SIF image not found: ${IMAGE}" >&2
  echo "Hint: singularity pull docker://biochunan/esmfold-image:root-devel (or :root-runtime)" >&2
  exit 2
fi

if [ ! -f "${INPUT_FASTA}" ]; then
  echo "[ERROR] Input FASTA not found: ${INPUT_FASTA}" >&2
  exit 2
fi

# -----------------------------
# Bindings (root image uses /root)
# -----------------------------

BIND_ARGS=(
  -B "${INPUT_FASTA}:/root/input.fasta"
  -B "${OUT_DIR}:/root/output"
)

if [ -n "${CHECKPOINTS_HOST}" ]; then
  BIND_ARGS+=( -B "${CHECKPOINTS_HOST}:/root/.cache/torch/hub/checkpoints" )
fi

# Try to locate host libcuda.so.1 and bind only that file (fallback to --nv)
HOST_LIBCUDA_PATH=""
if command -v ldconfig >/dev/null 2>&1; then
  HOST_LIBCUDA_PATH=$(ldconfig -p 2>/dev/null | awk '/libcuda\.so\.1/{print $NF; exit}') || true
fi
if [ -z "${HOST_LIBCUDA_PATH}" ]; then
  for p in \
    /usr/lib64 \
    /usr/lib/x86_64-linux-gnu \
    /lib/x86_64-linux-gnu \
    /lib64 \
    /run/nvidia/driver/usr/lib64 \
    /run/nvidia/drivers/usr/lib64 \
    /run/nvidia/driver/usr/lib/x86_64-linux-gnu \
    /run/nvidia/drivers/usr/lib/x86_64-linux-gnu; do
    if [ -f "$p/libcuda.so.1" ]; then HOST_LIBCUDA_PATH="$p/libcuda.so.1"; break; fi
  done
fi

EXTRA_BINDS=()
if [ -n "${HOST_LIBCUDA_PATH}" ] && [ -f "${HOST_LIBCUDA_PATH}" ]; then
  echo "[INFO] Host libcuda.so.1 found: ${HOST_LIBCUDA_PATH}"
  EXTRA_BINDS+=( -B "${HOST_LIBCUDA_PATH}:/host_libs/libcuda.so.1" )
  EXTRA_BINDS+=( -B "${HOST_LIBCUDA_PATH}:/usr/local/nvidia/lib64/libcuda.so.1" )
  EXTRA_BINDS+=( -B "${HOST_LIBCUDA_PATH}:/usr/local/nvidia/lib64/libcuda.so" )
else
  echo "[WARN] Could not find host libcuda.so.1; relying on --nv binds"
fi

# GPU flag
NV_FLAG=(--nv)
USE_GPU="Yes"
if [ -n "${CPU_ONLY}" ]; then
  NV_FLAG=()
  USE_GPU="No (CPU only)"
fi

echo "[INFO] Image          : ${IMAGE}"
echo "[INFO] Input FASTA    : ${INPUT_FASTA}"
echo "[INFO] Output dir     : ${OUT_DIR}"
if [ -n "${CHECKPOINTS_HOST}" ]; then
  echo "[INFO] Checkpoints    : ${CHECKPOINTS_HOST} -> /root/.cache/torch/hub/checkpoints"
fi
echo "[INFO] Recycles       : ${NUM_RECYCLES}"
echo "[INFO] Max tokens/batch: ${MAX_TOKENS_PER_BATCH}"
echo "[INFO] Chunk size     : ${CHUNK_SIZE}"
echo "[INFO] Using GPU      : ${USE_GPU}"
if [ -n "${CPU_OFFLOAD}" ] && [ "${CPU_OFFLOAD}" != "0" ]; then
  echo "[INFO] CPU offload    : Enabled"
fi

# -----------------------------
# Run ESMFold
# -----------------------------

# Build optional flags
EXTRA_FLAGS=""
if [ -n "${CPU_ONLY}" ] && [ "${CPU_ONLY}" != "0" ]; then
  EXTRA_FLAGS="${EXTRA_FLAGS} --cpu-only"
fi
if [ -n "${CPU_OFFLOAD}" ] && [ "${CPU_OFFLOAD}" != "0" ]; then
  EXTRA_FLAGS="${EXTRA_FLAGS} --cpu-offload"
fi

set -x
singularity exec "${NV_FLAG[@]}" \
  --pwd /root \
  "${BIND_ARGS[@]}" \
  "${EXTRA_BINDS[@]}" \
  "${IMAGE}" \
  zsh -lc "\
    source /root/.zshrc && \
    conda activate py39-esmfold && \
    esm-fold \
      -i /root/input.fasta \
      -o /root/output \
      --num-recycles ${NUM_RECYCLES} \
      --max-tokens-per-batch ${MAX_TOKENS_PER_BATCH} \
      --chunk-size ${CHUNK_SIZE} \
      ${EXTRA_FLAGS} \
  "
set +x

echo "[INFO] Prediction complete. Outputs in: ${OUT_DIR}"
