#!/usr/bin/env node
/*
 * tgs2gif.js — render a Telegram .tgs (gzipped Lottie JSON) to GIF.
 *
 * Uses lottie-web inside the locally installed Google Chrome via puppeteer-core.
 * Frames are written as PNG, then assembled by ./tgconvert --frames.
 *
 * usage:
 *   node tgs2gif.js input.tgs output.gif [--width 512] [--fps 30]
 */

const fs = require('fs');
const os = require('os');
const path = require('path');
const zlib = require('zlib');
const { execFileSync } = require('child_process');
const puppeteer = require('puppeteer-core');

const CHROME_CANDIDATES = [
  '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
  '/Applications/Chromium.app/Contents/MacOS/Chromium',
  '/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge',
];

function findChrome() {
  for (const candidate of CHROME_CANDIDATES) {
    if (fs.existsSync(candidate)) return candidate;
  }
  throw new Error('Chrome/Chromium not found; install Google Chrome or edit CHROME_CANDIDATES');
}

function parseArgs(argv) {
  const args = { input: null, output: null, width: 512, fps: 0 };
  const rest = [];
  for (let i = 2; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === '--width') args.width = parseInt(argv[++i], 10);
    else if (arg === '--fps') args.fps = parseInt(argv[++i], 10);
    else rest.push(arg);
  }
  args.input = rest[0];
  args.output = rest[1];
  return args;
}

async function main() {
  const args = parseArgs(process.argv);
  if (!args.input) {
    console.error('usage: node tgs2gif.js input.tgs output.gif [--width 512] [--fps 30]');
    process.exit(2);
  }
  const output = args.output || args.input.replace(/\.tgs$/i, '.gif');

  const raw = fs.readFileSync(args.input);
  const json = zlib.gunzipSync(raw).toString('utf8');
  const animation = JSON.parse(json);
  if (!animation.layers || !animation.layers.length) {
    throw new Error('tgs has no layers');
  }

  const fps = args.fps || animation.fr || 30;
  const duration = (animation.op || 60) / (animation.fr || fps);
  const totalFrames = Math.max(1, Math.round(duration * fps));

  const workDir = fs.mkdtempSync(path.join(os.tmpdir(), 'tgs-'));
  const lottiePath = require.resolve('lottie-web/build/player/lottie.min.js');
  const lottieSource = fs.readFileSync(lottiePath, 'utf8');

  const browser = await puppeteer.launch({
    executablePath: findChrome(),
    headless: 'new',
    args: ['--no-sandbox', '--disable-gpu', '--allow-file-access-from-files'],
  });

  try {
    const page = await browser.newPage();
    await page.setViewport({ width: args.width, height: args.width, deviceScaleFactor: 1 });
    await page.setContent(`<!doctype html><html><head><meta charset="utf-8">
      <style>html,body{margin:0;padding:0;background:transparent}canvas{display:block}</style>
      </head><body><div id="stage"></div>
      <script>${lottieSource}</script></body></html>`);

    await page.evaluate((animationData) => {
      const stage = document.getElementById('stage');
      stage.style.width = animationData.w + 'px';
      stage.style.height = animationData.h + 'px';
      window.__anim = window.lottie.loadAnimation({
        container: stage,
        renderer: 'canvas',
        loop: false,
        autoplay: false,
        animationData,
        rendererSettings: {
          clearCanvas: true,
          preserveAspectRatio: 'xMidYMid meet',
        },
      });
    }, animation);

    // Wait for lottie to create the canvas.
    await page.waitForSelector('#stage canvas', { timeout: 10000 });

    const canvasSize = await page.evaluate(() => {
      const c = document.querySelector('#stage canvas');
      return { width: c.width, height: c.height };
    });
    console.error('tgs2gif: canvas', canvasSize.width, 'x', canvasSize.height,
                  'animation', animation.w, 'x', animation.h);
    const maxSide = Math.max(canvasSize.width, canvasSize.height) || args.width;
    const scale = args.width / maxSide;

    for (let index = 0; index < totalFrames; index++) {
      const dataUrl = await page.evaluate((frame) => {
        window.__anim.goToAndStop(frame, true);
        const canvas = document.querySelector('#stage canvas');
        return canvas.toDataURL('image/png');
      }, index);

      const base64 = dataUrl.replace(/^data:image\/png;base64,/, '');
      fs.writeFileSync(path.join(workDir, `frame_${String(index).padStart(5, '0')}.png`),
                       Buffer.from(base64, 'base64'));
    }

    // Scale frames to the requested width with sips (built into macOS).
    if (scale !== 1) {
      for (const name of fs.readdirSync(workDir)) {
        execFileSync('/usr/bin/sips', ['-Z', String(args.width),
          path.join(workDir, name), '--out', path.join(workDir, name)], { stdio: 'ignore' });
      }
    }

    const converter = path.join(__dirname, 'tgconvert');
    execFileSync(converter, ['--frames', workDir, '-o', output, '--fps', String(fps)], { stdio: 'inherit' });
    console.error(`tgs2gif: ${totalFrames} frames, ${fps} fps -> ${output}`);
  } finally {
    await browser.close();
    fs.rmSync(workDir, { recursive: true, force: true });
  }
}

main().catch((error) => {
  console.error('tgs2gif:', error.message);
  process.exit(1);
});
