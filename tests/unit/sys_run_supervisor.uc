'use strict';

// The former shell timer/FIFO protocol no longer exists. Exercise its replacement
// at the real target/supervisor boundaries, including malformed evidence and faults.
import * as fs from 'fs';
const ROOT = fs.realpath(sourcepath(0, true) + '/../..');
export const cases = [{ name: 'GNU supervisor execution and failure contracts', expect: 0 }];
export function run(c) {
	return system([ 'env', `UCODE=${ROOT}/tests/host/ucode`, 'python3', `${ROOT}/tests/offline/test_sys_wrapper.py` ]);
};
