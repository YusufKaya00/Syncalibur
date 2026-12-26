#!/usr/bin/env node
"use strict";
const quote = /["'`]/g, open = /[({[]/, slash = /\/[/]*/;
const parts = "a/b".split(/[(/]/);
const half = parts.length / 2; // don't (
if (/\(/.test("(")) {
  return module.exports = `a ${parts.map(p => `<${p}>`).join("}")} b`;
}
/* after a comment */
[1].map(x => /* note */ /\)/.test(x));
