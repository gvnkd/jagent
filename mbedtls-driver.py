# Builds the mbedTLS that stdlib/Extensions/Tls links against, using the compiler repository's own
# native-library builder, so the library, its configuration header, the C glue and the pkparse
# patch are byte-for-byte what the repository produces. Driven by mbedtls-jai.nix; it reads its
# inputs from the environment and writes libmbedtls.a / libmbedtls.so / licenses into MBEDTLS_OUT.
import json
import os
import sys
from pathlib import Path

# The repository's tools tree, copied into the build directory by the derivation so the builder
# resolves the checkout root (and with it the manifest and the glue) to a real directory.
tools = Path(os.environ["JAGENT_TOOLS"])
sys.path.insert(0, str(tools))

from native import build_native_libs as native  # noqa: E402

manifest = json.loads((tools / "native" / "native-libs.json").read_text())
library = manifest["libraries"]["mbedtls"]
source = manifest["sources"]["mbedtls"]

src = Path(os.environ["MBEDTLS_SRC"])
out = Path(os.environ["MBEDTLS_OUT"])
platform = os.environ["MBEDTLS_PLAT"]

native.build("mbedtls", library, src, out, platform)
native.copy_licenses("mbedtls", source, src, out)
