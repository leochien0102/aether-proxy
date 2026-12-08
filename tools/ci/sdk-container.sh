#!/bin/bash
set -euo pipefail
cd /builder
bash /ci/sdk-setup.sh /ci/sdk-wget.sh
exec /bin/bash /entrypoint.sh
