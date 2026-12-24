// UCI strings are bytes in ucode. Decode strictly before counting code points.
export function normalize(value) {
	if (type(value) != 'string') return null;
	let points = [], offsets = [];
	for (let i = 0; i < length(value);) {
		push(offsets, i);
		let first = ord(value, i++), cp = first, count = 0;
		if (first >= 0xc2 && first <= 0xdf) { cp = first & 31; count = 1; }
		else if (first >= 0xe0 && first <= 0xef) { cp = first & 15; count = 2; }
		else if (first >= 0xf0 && first <= 0xf4) { cp = first & 7; count = 3; }
		else if (first >= 0x80) return null;
		for (let j = 0; j < count; j++) {
			if (i >= length(value)) return null;
			let next = ord(value, i++);
			if (next < 0x80 || next > 0xbf) return null;
			cp = (cp << 6) | (next & 63);
		}
		if ((count == 1 && cp < 0x80) || (count == 2 && cp < 0x800) ||
		    (count == 3 && cp < 0x10000) || cp > 0x10ffff || (cp >= 0xd800 && cp <= 0xdfff)) return null;
		// The four themes render translated menu strings through LuCI E().
		// Exclude HTML metacharacters rather than interpreting user text as markup.
		if (cp < 32 || (cp >= 127 && cp <= 159) || cp == 0x200b || cp == 0x200e || cp == 0x200f ||
		    (cp >= 0x2028 && cp <= 0x202e) || (cp >= 0x2060 && cp <= 0x206f) || cp in [60, 62, 38]) return null;
		push(points, cp);
	}
	push(offsets, length(value));
	let whitespace = [32, 160, 0x1680, 0x202f, 0x205f, 0x3000, 0xfeff];
	let start = 0, end = length(points);
	while (start < end && (points[start] in whitespace || (points[start] >= 0x2000 && points[start] <= 0x200a))) start++;
	while (end > start && (points[end - 1] in whitespace || (points[end - 1] >= 0x2000 && points[end - 1] <= 0x200a))) end--;
	if (end - start > 24) return null;
	return substr(value, offsets[start], offsets[end] - offsets[start]);
};
