#!/usr/bin/env node
// Regenerates SaperePotere/Web/index.html from the sibling GPL-3.0 web port.
// The only functional substitutions are the native Net transport and removal
// of the browser install prompt; game screens and assets stay upstream.
import fs from 'node:fs';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const iosRoot = path.resolve(here, '..');
const upstream = path.resolve(iosRoot, '..', 'reverse-of-power-web-version');
const src = path.join(upstream, 'src');
const webOut = path.join(iosRoot, 'SaperePotere', 'Web');

const readUpstream = (rel) => fs.readFileSync(path.join(src, rel), 'utf8');
const nativeNet = fs.readFileSync(path.join(webOut, 'native-net.js'), 'utf8');
const noInstall = "const Install = { init() {} };\n";

function include(text, depth = 0) {
  if (depth > 10) throw new Error('Include annidati troppo profondi');
  let replacements = 0;
  const expanded = text.replace(/\/\*@@include ([^@]+)@@\*\//g, (_, rawRel) => {
    replacements += 1;
    const rel = rawRel.trim();
    if (rel === 'web/js/net.js') return nativeNet;
    if (rel === 'web/js/install.js') return noInstall;
    return readUpstream(rel);
  });
  if (replacements === 0) return expanded;
  return include(expanded, depth + 1);
}

function replaceRequired(text, from, to) {
  if (!text.includes(from)) {
    throw new Error(`Sostituzione upstream non trovata: ${from.slice(0, 100)}`);
  }
  return text.replace(from, to);
}

const icon = fs.readFileSync(path.join(src, 'web', 'generated', 'icon.png')).toString('base64');
let html = replaceRequired(include(readUpstream('web/index.html')), '@@ICON@@', icon);
if (html.includes('@@include') || html.includes('@@ICON@@')) {
  throw new Error('Include o icona non espansi nella pagina generata');
}
if (!html.includes('KIP_NATIVE_NET_VERSION=')) {
  throw new Error('Trasporto nativo non incluso nella pagina generata');
}

// Native bundle: no web manifest or separate icon file is served.
for (const [from, to] of [
  ['<link rel="manifest" href="manifest.webmanifest">\n', ''],
  ['<link rel="icon" href="icon.png">\n', ''],
  ['<title>Knowledge is Power controller</title>', '<title>Sapere è Potere controller</title>'],
  [
    "text: 'Play along on this phone. No app needed, works with the original game and Decades.'",
    "text: 'Controller non ufficiale per iPhone. Funziona con il gioco originale e Decades, senza computer.'",
  ],
  ["text: 'Connecting to the relay…'", "text: 'Avvio del controller…'"],
  ["text: 'Change relay address'", "text: 'Problemi di connessione?'"],
  ["text: 'Where is the relay?'", "text: 'Connessione diretta'"],
  [
    "text: 'Open the link shown by kip-relay on your computer, or type its address here.'",
    "text: 'Controlla che iPhone e PlayStation siano sulla stessa Wi-Fi, poi riapri l’app.'",
  ],
  // Native UserDefaults persistence wins if localStorage on kip:// is reset.
  [
    "let id = store.get('uid');",
    "let id = window.__kipDeviceUid || store.get('uid');",
  ],
]) {
  html = replaceRequired(html, from, to);
}

const scriptMatch = html.match(/<script>([\s\S]*)<\/script>/);
if (!scriptMatch) throw new Error('Inline script not found in generated HTML');
const checkFile = path.join(webOut, '.check-native-page.js');
fs.writeFileSync(checkFile, scriptMatch[1]);
try {
  execFileSync(process.execPath, ['--check', checkFile], { stdio: 'inherit' });
} finally {
  fs.unlinkSync(checkFile);
}

fs.writeFileSync(path.join(webOut, 'index.html'), html);
console.log(`Wrote ${path.join(webOut, 'index.html')} (${Math.round(html.length / 1024)} KB)`);
