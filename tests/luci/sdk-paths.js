'use strict';
const path = require('node:path');
const root = path.resolve(__dirname, '../..');
// Local linked-worktree layout is a convenience; CI can point at any SDK/install tree.
const actions = path.resolve(root, '../../../openwrt-actions');
module.exports = {
	resources: process.env.AP_LUCI_SDK_RESOURCES || path.join(actions, 'shared/feeds/luci/modules/luci-base/htdocs/luci-static/resources'),
	themes: process.env.AP_LUCI_THEME_RESOURCES || path.join(actions, 'build/rockchip/build_dir/target-aarch64_generic_musl/root-rockchip/www/luci-static/resources')
};
