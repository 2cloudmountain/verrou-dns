// Which host names do YouTube, Reddit, X, Instagram and TikTok really
// contact, and which of them the block templates miss (decision 001,
// checklist m1.md part 2). Opens each service in a headless Chromium, plus
// yt-dlp for YouTube, records every requested host, then compares with
// assets/templates/<id>.json. Read-only: changes nothing on the machine.
//
//   node .github/ci/template-domains.mjs [outDir]
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { chromium } from 'playwright';

const outDir = process.argv[2] ?? 'build/template-domains';
const video = 'jNQXAC9IVRw'; // "Me at the zoo": the first YouTube video.

const services = {
  youtube: [
    'https://www.youtube.com/',
    `https://www.youtube.com/watch?v=${video}`,
    `https://www.youtube.com/shorts/`,
    `https://www.youtube-nocookie.com/embed/${video}`,
    'https://m.youtube.com/',
    'https://www.youtubekids.com/',
    'https://music.youtube.com/',
  ],
  reddit: [
    'https://www.reddit.com/',
    'https://www.reddit.com/r/pics/',
    'https://old.reddit.com/',
    'https://www.reddit.com/r/pics/top/?t=week',
  ],
  x: ['https://x.com/', 'https://x.com/X', 'https://twitter.com/', 'https://t.co/'],
  instagram: [
    'https://www.instagram.com/',
    'https://www.instagram.com/instagram/',
    'https://www.instagram.com/explore/',
  ],
  tiktok: [
    'https://www.tiktok.com/',
    'https://www.tiktok.com/@tiktok',
    'https://www.tiktok.com/explore',
  ],
};

function covered(host, domains) {
  return domains.some((d) => host === d || host.endsWith(`.${d}`));
}

// Registrable domain, close enough for these services (no full public
// suffix list): the last two labels, three under a two-letter ccTLD's
// co/com/net/org.
function site(host) {
  const labels = host.split('.');
  if (labels.length < 3) return host;
  const [sld, tld] = labels.slice(-2);
  const n = tld.length === 2 && ['co', 'com', 'net', 'org'].includes(sld) ? 3 : 2;
  return labels.slice(-n).join('.');
}

function hostOf(url) {
  try {
    const u = new URL(url);
    return ['http:', 'https:', 'ws:', 'wss:'].includes(u.protocol)
      ? u.hostname.toLowerCase()
      : null;
  } catch {
    return null;
  }
}

async function browse(browser, urls) {
  const hosts = new Map(); // host -> number of requests
  const notes = [];
  const context = await browser.newContext({
    locale: 'fr-FR',
    viewport: { width: 1280, height: 900 },
  });
  context.on('request', (request) => {
    const host = hostOf(request.url());
    if (host) hosts.set(host, (hosts.get(host) ?? 0) + 1);
  });
  for (const url of urls) {
    console.log(`${new Date().toISOString()} ${url}`);
    const page = await context.newPage();
    try {
      await withTimeout(visit(page, url, notes), 90000, url);
    } catch (e) {
      notes.push(`${url} → ERREUR ${String(e.message).split('\n')[0]}`);
    }
    await withTimeout(page.close(), 10000, 'close').catch(() => {});
  }
  await withTimeout(context.close(), 15000, 'context').catch(() => {});
  return { hosts, notes };
}

function withTimeout(promise, ms, what) {
  let timer;
  return Promise.race([
    promise,
    new Promise((_, reject) => {
      timer = setTimeout(() => reject(new Error(`timed out (${what})`)), ms);
    }),
  ]).finally(() => clearTimeout(timer));
}

async function visit(page, url, notes) {
  const response = await page.goto(url, {
    waitUntil: 'domcontentloaded',
    timeout: 45000,
  });
  notes.push(`${url} → ${response?.status() ?? '?'} (${page.url()})`);
  await page.waitForTimeout(8000);
  // Scroll and try to start a video: more media hosts show up.
  for (let i = 0; i < 4; i++) {
    await page.mouse.wheel(0, 1500).catch(() => {});
    await page.waitForTimeout(1500);
  }
  await page.keyboard.press('k').catch(() => {});
  // Never wait for play(): its promise may never settle (autoplay).
  await page
    .evaluate(() => {
      document.querySelector('video')?.play()?.catch(() => {});
    })
    .catch(() => {});
  await page.waitForTimeout(10000);
}

function ytDlpHosts() {
  const hosts = new Map();
  const notes = [];
  const add = (h) => h && hosts.set(h, (hosts.get(h) ?? 0) + 1);
  try {
    const traffic = execFileSync(
      'yt-dlp',
      ['--print-traffic', '--simulate', '--no-warnings',
        `https://www.youtube.com/watch?v=${video}`],
      { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], timeout: 180000 },
    );
    for (const m of traffic.matchAll(/^Host: ([^\s\\']+)/gim)) add(m[1].toLowerCase());
    for (const m of traffic.matchAll(/https?:\/\/([a-z0-9.-]+)/gi)) add(m[1].toLowerCase());
    notes.push('yt-dlp --print-traffic : OK');
  } catch (e) {
    notes.push(`yt-dlp --print-traffic : ERREUR ${String(e.stderr ?? e.message).split('\n').slice(-3).join(' ')}`);
  }
  try {
    const urls = execFileSync(
      'yt-dlp',
      ['-g', '--no-warnings', `https://www.youtube.com/watch?v=${video}`],
      { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], timeout: 180000 },
    );
    for (const line of urls.split('\n')) add(hostOf(line.trim()));
    notes.push('yt-dlp -g : OK');
  } catch (e) {
    notes.push(`yt-dlp -g : ERREUR ${String(e.stderr ?? e.message).split('\n').slice(-3).join(' ')}`);
  }
  return { hosts, notes };
}

const browser = await chromium.launch();
const report = {};
for (const [id, urls] of Object.entries(services)) {
  console.log(`== ${id}`);
  const template = JSON.parse(
    fs.readFileSync(path.join('assets', 'templates', `${id}.json`), 'utf8'),
  );
  const { hosts, notes } = await browse(browser, urls);
  if (id === 'youtube') {
    const extra = ytDlpHosts();
    for (const [h, n] of extra.hosts) hosts.set(h, (hosts.get(h) ?? 0) + n);
    notes.push(...extra.notes);
  }
  const bySite = {};
  for (const [host, count] of [...hosts].sort()) {
    const s = site(host);
    bySite[s] ??= { covered: covered(host, template.domains), hosts: {} };
    bySite[s].hosts[host] = count;
    if (!covered(host, template.domains)) bySite[s].covered = false;
  }
  const unused = template.domains.filter(
    (d) => ![...hosts.keys()].some((h) => covered(h, [d])),
  );
  report[id] = { notes, bySite, unusedTemplateDomains: unused };
}
await browser.close();

fs.mkdirSync(outDir, { recursive: true });
fs.writeFileSync(
  path.join(outDir, 'template-domains.json'),
  JSON.stringify(report, null, 2),
);

let md = '# Domains contacted per service\n';
for (const [id, r] of Object.entries(report)) {
  md += `\n## ${id}\n\n`;
  for (const n of r.notes) md += `- ${n}\n`;
  md += '\n| Site | Covered | Names (queries) |\n|---|---|---|\n';
  for (const [s, v] of Object.entries(r.bySite)) {
    const names = Object.entries(v.hosts)
      .map(([h, n]) => `${h} (${n})`)
      .join(', ');
    md += `| ${s} | ${v.covered ? 'oui' : '**non**'} | ${names} |\n`;
  }
  md += `\nTemplate domains never seen: ${r.unusedTemplateDomains.join(', ') || 'none'}\n`;
}
fs.writeFileSync(path.join(outDir, 'template-domains.md'), md);
if (process.env.GITHUB_STEP_SUMMARY) {
  fs.appendFileSync(process.env.GITHUB_STEP_SUMMARY, md);
}
console.log(md);
