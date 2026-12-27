import fs from 'node:fs';
import path from 'node:path';
import assert from 'node:assert/strict';
import {locales} from '../src/content.mjs';
import {config} from '../src/site-config.mjs';
import {guides} from '../src/seo-content.mjs';
const root=path.resolve(import.meta.dirname,'..'), dist=path.join(root,'dist');
const pages=['','features','pricing','support','privacy','terms','purchase-policy'];
const localePages=l=>[...pages,...(guides[l]?['guides',...guides[l].map(g=>`guides/${g.slug}`)]:[])];
const keys=Object.keys(locales.en).sort();
assert.deepEqual(Object.keys(locales).sort(),config.locales.toSorted());
assert.equal(config.appStoreURL,'https://apps.apple.com/app/id6831987490','Verified public App Store identity');
assert.equal(config.appStoreID,'6831987490');
const counts={pages:0,internalLinks:0,images:0,structuredData:0,guides:0};
const allURLs=[];
for(const [l,t] of Object.entries(locales)){
 assert.deepEqual(Object.keys(t).sort(),keys,`${l} translation key parity`);
 for(const k of ['features','process','faq','privacy','terms','purchase'])assert.equal(t[k].length,locales.en[k].length,`${l}/${k} content coverage`);
 const titles=new Set(),descriptions=new Set();
 for(const p of localePages(l)){
 const file=path.join(dist,l,p,'index.html'), html=fs.readFileSync(file,'utf8');counts.pages++;
 const url=`${config.domain}/${l}/${p?`${p}/`:''}`;allURLs.push(url);
 const title=html.match(/<title>(.*?)<\/title>/)?.[1],description=html.match(/<meta name="description" content="([^"]+)"/)?.[1];
 assert.ok(title&&!titles.has(title),`${l}/${p} unique nonempty title`);titles.add(title);
 assert.ok(description&&!descriptions.has(description),`${l}/${p} unique nonempty description`);descriptions.add(description);
 assert.equal((html.match(/<h1[ >]/g)??[]).length,1,`${l}/${p} single H1`);
 assert.ok(html.includes(`<html lang="${l}"`),`${l}/${p} html language`);
 assert.ok(html.includes(`rel="canonical" href="${url}"`),`${l}/${p} canonical`);
 assert.ok(html.includes('hreflang="x-default"'),`${l}/${p} x-default`);
 for(const k of config.locales.filter(k=>localePages(k).includes(p)))assert.ok(html.includes(`hreflang="${k}"`),`${l}/${p} alternate ${k}`);
 for(const [,target] of html.matchAll(/rel="alternate" hreflang="[^"]+" href="([^"]+)"/g))assert.ok(fs.existsSync(path.join(dist,new URL(target).pathname,'index.html')),`${l}/${p} alternate exists ${target}`);
 assert.ok(html.includes('mailto:elber19960712@gmail.com'),`${l}/${p} contact`);
 assert.ok(html.includes('app-id=6831987490'),`${l}/${p} Smart App Banner identity`);
 assert.ok(html.includes('name="twitter:card"'),`${l}/${p} share metadata`);
 assert.ok(html.includes(`content="${config.publication==='public'?'index,follow':'noindex,nofollow'}"`),`${l}/${p} configured indexing`);
 assert.ok(!/YOUR-DOMAIN|TODO|Lorem ipsum|undefined|null|\$\d|€\d/.test(html),`${l}/${p} no missing/fictional content`);
 assert.ok(!/Stillmint%20availability|Ask about availability|咨询上线情况|not yet been confirmed|本站尚未确认/.test(html),`${l}/${p} no prelaunch CTA`);
 assert.ok(html.includes(`href="${config.appStoreURL}"`),`${l}/${p} direct download entry`);
 const storeLink=`href="${config.appStoreURL}"`;
 assert.ok(html.split('<footer')[1]?.includes(storeLink),`${l}/${p} footer download`);
 if(['','features','pricing'].includes(p)){
   const intro=html.split('<main id="main">')[1].split(/<div class="(?:hero-art|wrap features-detail|plan-grid)"/)[0];
   assert.ok(intro.includes(storeLink),`${l}/${p} introductory App Store link`);
   if(l==='en')assert.equal(html,fs.readFileSync(path.join(dist,p,'index.html'),'utf8'),`English alias /${p}`);
 }
 for(const [,link] of html.matchAll(/(?:href|src)="(\/[^\"]*)"/g)){
 const dest=path.join(dist,new URL(link,config.domain).pathname.replace(/^\//,''));assert.ok(fs.existsSync(dest),`${file} broken local link ${link}`);counts.internalLinks++;
 }
 for(const [,src] of html.matchAll(/<img[^>]*src="([^\"]+)"/g)){assert.ok(src.startsWith('/assets/'));counts.images++;}
 if(!p||p==='features')assert.ok(html.includes(`organize-${l}.png`),`${l}/${p} same-language actual app screenshot`);
 const scripts=[...html.matchAll(/<script([^>]*)>([\s\S]*?)<\/script>/g)];
 for(const [,attributes,json] of scripts){assert.equal(attributes.trim(),'type="application/ld+json"','No executable or tracking scripts');const data=JSON.parse(json);counts.structuredData++;assert.ok(!('aggregateRating' in data)&&!('offers' in data),'No fabricated ratings or market price');}
 if(!p){const app=scripts.map(([,a,json])=>JSON.parse(json)).find(x=>x['@type']==='SoftwareApplication');assert.equal(app?.downloadUrl,config.appStoreURL);}
 if(p.startsWith('guides/')){counts.guides++;assert.ok(html.includes('schema.org'));assert.ok(html.includes('support.apple.com'));assert.ok(!html.includes('hreflang="de"'),'Only available guide translations advertised');}
 }
}
for(const p of pages)assert.ok(fs.existsSync(path.join(dist,p,'index.html')),'Existing English route preserved');
assert.ok(!fs.readFileSync(path.join(dist,'assets/site.css'),'utf8').includes('@import'),'No external fonts/styles');
const sitemap=fs.readFileSync(path.join(dist,'sitemap.xml'),'utf8'), sitemapURLs=[...sitemap.matchAll(/<loc>(.*?)<\/loc>/g)].map(m=>m[1]);
assert.deepEqual(sitemapURLs.toSorted(),allURLs.toSorted(),'Every canonical page appears exactly once in sitemap');
assert.equal(new Set(sitemapURLs).size,counts.pages,'No duplicate sitemap URLs');
const robots=fs.readFileSync(path.join(dist,'robots.txt'),'utf8');
assert.ok(robots.includes(config.publication==='public'?`Sitemap: ${config.domain}/sitemap.xml`:'Disallow: /'),'Robots matches publication mode');
assert.equal(counts.guides,6,'Three complete guides in English and Simplified Chinese');
console.log('PASS',JSON.stringify(counts),'7 languages, verified downloads, page metadata, structured data, full sitemap and internal links.');
