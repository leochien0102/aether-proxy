'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
// Only the explicitly invoked SDK integration suite imports this helper.
for (const name of ['AP_LUCI_SDK_RESOURCES', 'AP_LUCI_THEME_RESOURCES'])
	assert.ok(process.env[name]?.trim(), `${name} is required for node --test tests/luci/product-name-sdk.cjs`);
const resources = process.env.AP_LUCI_SDK_RESOURCES;
const themes = process.env.AP_LUCI_THEME_RESOURCES;
for (const file of ['form.js', 'ui.js', 'validation.js'])
	assert.ok(fs.statSync(path.join(resources, file)).isFile(), `SDK resource missing: ${file}`);
for (const theme of ['bootstrap', 'design', 'proton2025', 'argon-plus'])
	assert.ok(fs.statSync(path.join(themes, 'menu-' + theme + '.js')).isFile(), `theme resource missing: ${theme}`);
module.exports = { resources, themes };
