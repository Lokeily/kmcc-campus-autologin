// 用 Puppeteer 驱动浏览器录制 Canvas 动画 + 配音 + BGM
const puppeteer = require('puppeteer-core');
const fs = require('fs');
const path = require('path');

const ROOT = path.join(__dirname, '..');
const CHROME = 'C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe';
const CHUNK = 512 * 1024; // 512KB 分块

(async () => {
  const browser = await puppeteer.launch({
    executablePath: CHROME,
    headless: 'new',
    args: [
      '--no-sandbox', '--disable-setuid-sandbox',
      '--autoplay-policy=no-user-gesture-required',
      '--use-fake-ui-for-media-stream',
      '--mute-audio=false',
    ],
  });

  const page = await browser.newPage();
  await page.setViewport({ width: 1600, height: 900, deviceScaleFactor: 1 });
  const url = 'file:///' + path.join(ROOT, 'tools', 'recorder.html').replace(/\\/g, '/');
  await page.goto(url, { waitUntil: 'load' });
  await page.waitForFunction('window.__ready === true', { timeout: 30000 });
  console.log('页面就绪，开始录制 40 秒...');

  page.setDefaultTimeout(180000);
  const info = await page.evaluate(async () => await window.recordVideo());
  console.log('录制完成:', info.size, 'bytes,', info.type);

  // 分块读取 Base64
  const totalChunks = Math.ceil(info.size / CHUNK);
  const buffers = [];
  for (let i = 0; i < totalChunks; i++) {
    const b64 = await page.evaluate(async (offset, len) => {
      const blob = window.__recordedBlob;
      const slice = blob.slice(offset, offset + len);
      const ab = await slice.arrayBuffer();
      const bytes = new Uint8Array(ab);
      let s = '';
      for (let j = 0; j < bytes.length; j += 8192) {
        s += String.fromCharCode.apply(null, bytes.subarray(j, j + 8192));
      }
      return btoa(s);
    }, i * CHUNK, CHUNK);
    buffers.push(Buffer.from(b64, 'base64'));
    process.stdout.write(`\r读取 ${i + 1}/${totalChunks}`);
  }
  console.log('');

  const out = path.join(ROOT, 'dist', 'KMCC杨林校园网无感连接-宣传片.webm');
  fs.writeFileSync(out, Buffer.concat(buffers));
  console.log('保存:', out, fs.statSync(out).size, 'bytes');

  await browser.close();
})().catch(e => { console.error('录制失败:', e.message); process.exit(1); });
