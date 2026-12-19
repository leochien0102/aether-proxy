'use strict';
import * as production_constants from '../../../../aether-proxy/src/lib/const.uc';

let constants = global.recovery_constants ?? production_constants;
export const PROG = constants.PROG;
export const PROG_EXEC = constants.PROG_EXEC;
export const PROC_DIR = constants.PROC_DIR;
export const STATE_FILE = constants.STATE_FILE;
export const STOPPED_BY_USER_FILE = constants.STOPPED_BY_USER_FILE;
export const UPDATE_SERVICE_NAME = constants.UPDATE_SERVICE_NAME;
export const UPDATE_INIT = constants.UPDATE_INIT;
export const UPDATE_RESTART_TIMEOUT_SECS = constants.UPDATE_RESTART_TIMEOUT_SECS;
export const UPDATE_SERVICE_WAIT_SECS = constants.UPDATE_SERVICE_WAIT_SECS;
export const UPDATE_PACKAGE_POLL_SECS = constants.UPDATE_PACKAGE_POLL_SECS;
export const UPDATE_TEST_WAIT_ENV = constants.UPDATE_TEST_WAIT_ENV;
export const UPDATE_TEST_POLL_ENV = constants.UPDATE_TEST_POLL_ENV;
