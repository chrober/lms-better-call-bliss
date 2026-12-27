"""Exercise provider-specific optimizer launch environments with fake values."""

import os
import runpy
import sys

provider_id, delegate = sys.argv[1:3]
expected = {
    "native-first": ("first-secret", None),
    "native-second": (None, "second-secret"),
}[provider_id]
assert (os.environ.get("PRIVATE_A"), os.environ.get("PRIVATE_B")) == expected
assert "BLISS_GUIDANCE_PROVIDER_ENV_V1" not in os.environ
sys.argv = [delegate, provider_id]
runpy.run_path(delegate, run_name="__main__")
