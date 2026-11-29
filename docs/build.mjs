import fs from 'node:fs';
import path from 'node:path';
import { marked } from 'marked';
import puppeteer from 'puppeteer';

const root = process.cwd();
const outDir = path.join(root, 'report');
fs.mkdirSync(outDir, { recursive: true });

const chrome = 'C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe';

const css = `
  @page { size: A4; margin: 17mm 15mm 15mm 15mm; }
  @page landscape { size: A4 landscape; margin: 11mm 12mm 11mm 12mm; }

  * { box-sizing: border-box; }
  html { -webkit-print-color-adjust: exact; print-color-adjust: exact; }
  body {
    font-family: "Segoe UI", "Helvetica Neue", Arial, sans-serif;
    font-size: 10.1pt; line-height: 1.40; color: #1e293b; margin: 0;
  }
  p { margin: 0 0 2.0mm; text-align: justify; hyphens: auto; }
  h1, h2, h3 { font-family: "Segoe UI Semibold", "Segoe UI", Arial, sans-serif; }
  h2 {
    font-size: 15.5pt; color: #1e1b4b; margin: 6.0mm 0 2.3mm;
    padding-bottom: 1.4mm; border-bottom: 2px solid #e0e7ff;
    break-after: avoid;
  }
  h3 { font-size: 11.2pt; color: #312e81; margin: 4.2mm 0 1.4mm; break-after: avoid; }
  strong { color: #0f172a; }
  a { color: #4338ca; text-decoration: none; }
  ul, ol { margin: 0 0 2.4mm 5mm; padding: 0; }
  li { margin-bottom: 1.1mm; }
  code {
    font-family: Consolas, "Cascadia Mono", monospace; font-size: 8.7pt;
    background: #f1f5f9; color: #0f172a; padding: 0.25mm 1mm; border-radius: 1.5px;
  }
  pre {
    background: #0f172a; color: #e2e8f0; padding: 3mm 3.5mm; border-radius: 1.5mm;
    font-size: 8.3pt; line-height: 1.38; overflow: hidden; break-inside: avoid;
    margin: 2mm 0 3mm;
  }
  pre code { background: none; color: inherit; padding: 0; font-size: inherit; }
  table {
    width: 100%; border-collapse: collapse; font-size: 8.5pt;
    margin: 2mm 0 4mm; break-inside: auto;
  }
  tr { break-inside: avoid; }
  th {
    background: #eef2ff; color: #1e1b4b; text-align: left;
    padding: 1.5mm 1.8mm; border-bottom: 1px solid #c7d2fe; font-weight: 600;
  }
  td { padding: 1.3mm 1.8mm; border-bottom: 1px solid #e2e8f0; vertical-align: top; }
  tr:nth-child(even) td { background: #f8fafc; }
  figure { margin: 2.5mm 0 4mm; text-align: center; break-inside: avoid; }
  figure img { max-width: 100%; }
  figcaption { font-size: 8.3pt; color: #64748b; margin-top: 1.4mm; text-align: center; line-height: 1.35; }
  .landscape { page: landscape; }
  .pagebreak { break-after: page; }

  .cover { padding-top: 4mm; }
  .cover-kicker {
    font-size: 8.5pt; letter-spacing: 0.18em; text-transform: uppercase;
    color: #4f46e5; font-weight: 600;
  }
  .cover h1 {
    font-size: 33pt; line-height: 1.04; margin: 7mm 0 5mm;
    color: #0f172a; letter-spacing: -0.025em; max-width: 165mm;
  }
  .cover-sub { font-size: 12.5pt; line-height: 1.45; color: #334155; max-width: 150mm; }
  .cover-meta {
    margin-top: 9mm; font-size: 9.5pt; color: #475569;
    border-top: 1px solid #e2e8f0; border-bottom: 1px solid #e2e8f0;
    padding: 3mm 0;
  }
  .cover-stats { display: grid; grid-template-columns: repeat(5, 1fr); gap: 3.5mm; margin-top: 11mm; }
  .cover-stats > div { border-left: 3px solid #4f46e5; padding-left: 3mm; }
  .stat { display: block; font-size: 17pt; font-weight: 700; color: #1e1b4b; letter-spacing: -0.02em; }
  .label { display: block; font-size: 7.4pt; color: #64748b; text-transform: uppercase; letter-spacing: 0.05em; margin-top: 1mm; }
  .cover-foot { margin-top: 11mm; font-size: 8.8pt; color: #64748b; line-height: 1.55; max-width: 160mm; }
  .cover-toc { margin-top: 9mm; border-top: 1px solid #e2e8f0; padding-top: 4mm; }
  .toc-title { font-size: 7.8pt; letter-spacing: 0.16em; text-transform: uppercase; color: #4f46e5; font-weight: 600; margin-bottom: 2mm; }
  .toc-cols { display: grid; grid-template-columns: 1fr 1fr; gap: 0 12mm; font-size: 8.7pt; color: #334155; line-height: 1.8; }

  .toc { font-size: 9.4pt; }
  .toc div { border-bottom: 1px dotted #cbd5e1; padding: 1.4mm 0; }
  .toc span { float: right; color: #64748b; }
`;

const header = (title) => `<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<title>${title}</title>
<style>${css}</style></head><body>`;

function buildHtml(markdown, title) {
  const body = marked.parse(markdown, { gfm: true, breaks: false });
  return `${header(title)}${body}</body></html>`;
}

async function renderPdf(htmlPath, pdfPath, { footer = true } = {}) {
  const browser = await puppeteer.launch({
    executablePath: chrome,
    args: ['--no-sandbox', '--disable-setuid-sandbox', '--font-render-hinting=none'],
  });
  const page = await browser.newPage();
  await page.goto(`file:///${htmlPath.replace(/\\/g, '/')}`, { waitUntil: 'networkidle0' });
  await page.evaluate(async () => {
    await Promise.all(
      Array.from(document.images).map((img) =>
        img.complete ? Promise.resolve() : new Promise((resolve) => { img.onload = resolve; img.onerror = resolve; })
      )
    );
  });
  await page.pdf({
    path: pdfPath,
    preferCSSPageSize: true,
    printBackground: true,
    displayHeaderFooter: footer,
    headerTemplate: '<span></span>',
    footerTemplate:
      '<div style="width:100%;text-align:center;font-family:Segoe UI,Arial,sans-serif;font-size:7.5px;color:#94a3b8;margin-bottom:4mm;">' +
      '<span class="pageNumber"></span> / <span class="totalPages"></span></div>',
  });
  await browser.close();
}

const target = process.argv[2] || 'report';

if (target === 'report' || target === 'all') {
  const md = fs.readFileSync(path.join(root, 'docs', 'report.md'), 'utf8');
  const htmlPath = path.join(root, 'docs', 'report.html');
  fs.writeFileSync(htmlPath, buildHtml(md, 'E-commerce at 12,737 transactions per second'), 'utf8');
  await renderPdf(htmlPath, path.join(outDir, 'REPORT.pdf'));
  console.log('built report/REPORT.pdf');
}

if (target === 'qa' || target === 'all') {
  const md = fs.readFileSync(path.join(root, 'docs', 'defense-qa.md'), 'utf8');
  const htmlPath = path.join(root, 'docs', 'defense-qa.html');
  fs.writeFileSync(htmlPath, buildHtml(md, 'Defense question bank'), 'utf8');
  await renderPdf(htmlPath, path.join(outDir, 'DEFENSE-QA.pdf'));
  console.log('built report/DEFENSE-QA.pdf');
}

if (target === 'slides' || target === 'all') {
  const htmlPath = path.join(root, 'docs', 'slides.html');
  await renderPdf(htmlPath, path.join(outDir, 'SLIDES.pdf'), { footer: false });
  console.log('built report/SLIDES.pdf');
}
