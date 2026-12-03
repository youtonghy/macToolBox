#!/bin/sh
set -eu

# Official Microsoft.ML.OnnxRuntime package from nuget.org (Microsoft author
# signature + nuget.org repository signature). The GitHub release archive
# this script used before is no longer reachable. The package's osx-arm64
# dylib is the same CoreML-enabled build with install name
# @rpath/libonnxruntime.1.24.3.dylib; pinning the package hash fixes it.
version="1.24.3"
archive_name="microsoft.ml.onnxruntime.${version}.nupkg"
archive_url="https://api.nuget.org/v3-flatcontainer/microsoft.ml.onnxruntime/${version}/${archive_name}"
archive_sha256="e4ab3b236c1b803e1e7167fe9a75caa1b82a2fd4ae82abbd130937c07517bcdb"
project_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
runtime_dir="${project_dir}/.build/ocr-runtime"
ready_file="${runtime_dir}/.ready-${version}"

if [ -f "${ready_file}" ] \
    && [ -f "${runtime_dir}/include/onnxruntime_ep_c_api.h" ] \
    && [ -f "${runtime_dir}/lib/libonnxruntime.1.24.3.dylib" ]; then
    exit 0
fi

temporary_dir=$(mktemp -d "${TMPDIR:-/tmp}/toolbox-ocr-runtime.XXXXXX")
trap 'rm -rf "${temporary_dir}"' EXIT HUP INT TERM
archive_path="${temporary_dir}/${archive_name}"

curl --fail --location --proto '=https' --tlsv1.2 --output "${archive_path}" "${archive_url}"
actual_sha256=$(shasum -a 256 "${archive_path}" | awk '{print $1}')
if [ "${actual_sha256}" != "${archive_sha256}" ]; then
    echo "ONNX Runtime archive checksum mismatch" >&2
    exit 1
fi

extracted_dir="${temporary_dir}/package"
unzip -q "${archive_path}" \
    'build/native/include/*.h' \
    'runtimes/osx-arm64/native/libonnxruntime.dylib' \
    -d "${extracted_dir}"
staging_dir="${runtime_dir}.staging.$$"
rm -rf "${staging_dir}"
mkdir -p "${staging_dir}/include" "${staging_dir}/lib"
cp "${extracted_dir}"/build/native/include/*.h "${staging_dir}/include/"
cp "${extracted_dir}/runtimes/osx-arm64/native/libonnxruntime.dylib" \
    "${staging_dir}/lib/libonnxruntime.1.24.3.dylib"
install_name=$(otool -D "${staging_dir}/lib/libonnxruntime.1.24.3.dylib" | sed -n 2p)
if [ "${install_name}" != "@rpath/libonnxruntime.1.24.3.dylib" ]; then
    echo "ONNX Runtime dylib has unexpected install name: ${install_name}" >&2
    exit 1
fi
ln -s "libonnxruntime.1.24.3.dylib" "${staging_dir}/lib/libonnxruntime.dylib"
touch "${staging_dir}/.ready-${version}"

backup_dir="${runtime_dir}.old.$$"
if [ -e "${runtime_dir}" ] || [ -L "${runtime_dir}" ]; then
  rm -rf "${backup_dir}"
  mv "${runtime_dir}" "${backup_dir}"
fi
if ! mv "${staging_dir}" "${runtime_dir}"; then
  if [ -e "${backup_dir}" ]; then
    mv "${backup_dir}" "${runtime_dir}"
  fi
  exit 1
fi
rm -rf "${backup_dir}"
