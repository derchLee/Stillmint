import fs from 'node:fs';
import path from 'node:path';
import assert from 'node:assert/strict';
import {locales} from '../src/content.mjs';
import {config} from '../src/site-config.mjs';
const root=path.resolve(import.meta.dirname,'..'), dist=path.join(root,'dist');
const pages=['','features','pricing','support','privacy','terms','purchase-policy'];
const keys=Object.keys(locales.en).sort();
assert.deepEqual(Object.keys(locales).sort(),config.locales.toSorted());
const counts={pages:0,internalLinks:0,images:0};
for(const [l,t] of Object.entries(locales)){
 assert.deepEqual(Object.keys(t).sort(),keys,`${l} translation key parity`);
 for(const k of ['features','process','faq','privacy','terms','purchase'])assert.equal(t[k].length,locales.en[k].length,`${l}/${k} content coverage`);
 for(const p of pages){
 const file=path.join(dist,l,p,'index.html'), html=fs.readFileSync(file,'utf8');counts.pages++;
 assert.ok(html.includes(`<html lang="${l}"`),`${l}/${p} html language`);
 assert.ok(html.includes('hreflang="x-default"'),`${l}/${p} x-default`);
 for(const k of config.locales)assert.ok(html.includes(`hreflang="${k}"`),`${l}/${p} alternate ${k}`);
 assert.ok(html.includes('mailto:elber19960712@gmail.com'),`${l}/${p} contact`);
 assert.ok(html.includes('rel="canonical"'),`${l}/${p} canonical`);
 assert.ok(!/YOUR-DOMAIN|TODO|Lorem ipsum|undefined|null|\$\d|€\d/.test(html),`${l}/${p} no missing/fictional content`);
 for(const [,link] of html.matchAll(/(?:href|src)="(\/[^\"]*)"/g)){
 const dest=path.join(dist,link.replace(/^\//,''));assert.ok(fs.existsSync(dest),`${file} broken local link ${link}`);counts.internalLinks++;
 }
 for(const [,src] of html.matchAll(/<img[^>]*src="([^\"]+)"/g)){assert.ok(src.startsWith('/assets/'));counts.images++;}
 if(!p||p==='features')assert.ok(html.includes(`organize-${l}.png`),`${l}/${p} same-language actual app screenshot`);
 }
}
for(const p of pages)assert.ok(fs.existsSync(path.join(dist,p,'index.html')),'Existing English route preserved');
assert.ok(!fs.readFileSync(path.join(dist,'assets/site.css'),'utf8').includes('@import'),'No external fonts/styles');
console.log('PASS',JSON.stringify(counts),'7 complete languages; policies, locale routes, links, screenshots and content parity.');
