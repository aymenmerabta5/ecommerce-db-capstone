const fs = require('fs');
const dir = 'docs/diagrams';
for (const f of fs.readdirSync(dir).filter((x) => x.endsWith('.svg'))) {
  const s = fs.readFileSync(`${dir}/${f}`, 'utf8');
  const m = s.match(/viewBox="([^"]+)"/);
  console.log(f.padEnd(20), (m ? m[1] : 'no viewBox').padEnd(26), `${(fs.statSync(`${dir}/${f}`).size / 1024).toFixed(0)} KB`);
}
