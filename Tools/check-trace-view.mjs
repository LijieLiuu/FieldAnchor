// Offline controller smoke and regression tests. No browser, rendering or network.
import { readFileSync } from 'node:fs';
import { Script, createContext } from 'node:vm';
import assert from 'node:assert/strict';
const html=readFileSync(process.argv[2]||new URL('../BoxFieldLab/Docs/Media/Trace-Inspector.html',import.meta.url),'utf8');
assert.match(html,/default-src 'none'/);
assert.match(html,/virtual point 81 mm along local \+Y/);
assert.doesNotMatch(html,/position error/i);
assert.doesNotMatch(html,/https?:|file:|\/Users\/|\/private\/|__EVIDENCE__|fetch\(|\.open\(|XMLHttpRequest|WebSocket/);
const scripts=Array.from(html.matchAll(/<script[^>]*>([\s\S]*?)<\/script>/g),m=>m[1]);
assert.equal(scripts.length,2);
const data=JSON.parse(scripts[0]);
const strip=s=>s.replace(/<[^>]+>/g,'');
class Stub {
  constructor(){this.props={};this.dataset={};this.html=''}
  set innerHTML(value){this.html=value}
  get innerHTML(){return this.html}
  set textContent(value){this.html=String(value)}
  get textContent(){return strip(this.html)}
  setAttribute(key,value){this.props[key]=String(value)}
}
const nodes={};
for(const [_,id] of html.matchAll(/ id="([^"]+)"/g)){assert(!Object.hasOwn(nodes,id));nodes[id]=new Stub()}
nodes.evidence.textContent=scripts[0];
const $=id=>{assert(nodes[id],'Unknown ID '+id);return nodes[id]};
let keydown;
const sandbox=createContext({document:{getElementById:$,addEventListener(event,f){assert.equal(event,'keydown');keydown=f}}});
new Script(scripts[1]).runInContext(sandbox);
const tap=id=>$(id).onclick();
const attr=(id,name)=>$(id).props['aria-'+name];
const plain=id=>$(id).textContent;
function key(key,target=$('plot'),modified=false){
  let claimed=false;
  keydown({key,target,ctrlKey:modified,preventDefault(){claimed=true}});
  return claimed;
}
function clickMark(i){$('plot').onclick({target:{closest:selector=>{assert.equal(selector,'[data-n]');return{dataset:{n:String(i)}}}}})}
const t=v=>(v/1e6).toFixed(6);
const val=x=>x===null?'—':x.toFixed(3);
const cells=(id)=>Array.from($(id).innerHTML.matchAll(/<td[^>]*>(.*?)<\/td>/g),m=>strip(m[1]).trim());
function verify(c,n,mode){
  const r=c.rows[n], tie=c.room===5;
  assert.equal(plain('clock'),t(r.t)+' s');
  assert.equal(attr('plot','valuenow'),String(n+1));
  assert.equal(attr('plot','valuemax'),String(c.rows.length));
  assert(attr('plot','valuetext').includes(t(r.t)));
  assert(plain('announce').includes('Room '+c.room));
  assert(plain('announce').includes(mode?'noisy':'clean'));
  for(const k of [4,6,5])assert.equal(attr('room'+k,'pressed'),String(c.room===k));
  assert.equal(attr('clean','pressed'),String(mode===0));
  assert.equal(attr('noisy','pressed'),String(mode===1));
  assert.equal(attr('prev','disabled'),String(n===0));
  assert.equal(attr('next','disabled'),String(n===c.rows.length-1));
  assert.equal(attr('return','disabled'),String(c.focus===n));
  assert.equal(attr('return','label'),'Focus on query at '+t(c.rows[c.focus].t)+' seconds');
  const plot=$('plot').innerHTML;
  assert.equal((plot.match(/data-n="/g)||[]).length,c.rows.length);
  assert.equal((plot.match(/class="gap"/g)||[]).length,tie?0:1);
  assert.equal((plot.match(/class="mark missing/g)||[]).length,c.room===6?5:0);
  assert.equal((plot.match(/class="mark fallback/g)||[]).length,c.room===6?1:0);
  assert.equal((plot.match(/ selected/g)||[]).length,1);
  assert.equal(Number(plot.match(/class="mark [^"]*selected[^"]*" data-n="(\d+)"/)[1]),n);
  assert(!/undefined|NaN|Infinity|<path|<line/.test(plot));
  const a=r.e[mode], b=(r.de||r.e)[mode];
  assert.deepEqual(cells('errors'),a.flatMap((v,i)=>tie?[val(v),val(b[i])]:[val(v)]));
  if(r.s==='missing'){
    assert.equal(plain('tag'),'No score');
    assert.equal(plain('value'),'No score');
    assert(a.every(v=>v===null));
    assert.match(plain('note'),/no error/i);
  }else{
    assert(plain('value').includes(val(a[0])+' mm'));
    if(r.s==='fallback'){
      assert.match(plain('tag'),/fallback/i);
      assert.equal(a[0],a[2]);assert.equal(a[1],a[2]);
    }
  }
  const sources=[[r.p,r.a],[r.i,r.i+data.imuDelay]];
  if(tie)sources.push([r.di??r.i,(r.di??r.i)+data.imuDelay]);
  assert.deepEqual(cells('samples').map(v=>v.replace(/ ms$/,'')),
    sources.flatMap(([s,u])=>[t(s),t(u),((r.t-s)/1e3).toFixed(3)]));
  assert(sources.every(([s,u])=>s<=u&&u<=r.t));
  assert.equal(r.a-r.p,data.poseDelay);
}
verify(data.cases[0],data.cases[0].focus,0);
assert.match(plain('metric'),/Kalman error with specific force/);
assert.equal(plain('value'),'42.971 mm');
assert.match(plain('title'),/483\.334 ms/);
assert.match(plain('story'),/516\.667 ms/);
let count=0;
for(const c of data.cases){
  tap('room'+c.room);
  if(c.room===6)assert.match(plain('story'),/42\.658333 s/);
  if(c.room===5){
    assert.match(plain('title'),/0\.2 µs/);
    assert.match(plain('story'),/132\.4000002 s/);
    assert.equal(data.lateNS,200);
    assert.equal(c.rows[c.focus].i+data.imuDelay,c.rows[c.focus].t);
    assert.notEqual(c.rows[c.focus].i,c.rows[c.focus].di);
  }
  for(const mode of [0,1]){
    tap(mode?'noisy':'clean');
    verify(c,c.focus,mode);
    if(c.room===4)assert.equal(plain('value'),mode?'56.326 mm':'42.971 mm');
    assert(key('Home'));tap('prev');verify(c,0,mode);
    for(let n=0;n<c.rows.length;n++){
      if(n)assert(key('ArrowRight'));
      verify(c,n,mode);
      count++;
    }
    tap('next');verify(c,c.rows.length-1,mode);
    assert(!key('ArrowLeft',$('plot'),true));assert(!key('Tab'));
    for(const name of ['Home','End','ArrowDown','ArrowUp']){
      assert(!key(name,$('precision')));assert(!key(name,$('return')));
    }
    verify(c,c.rows.length-1,mode);
    for(let n=c.rows.length-2;n>=0;n--){
      if(n%2)tap('prev');else assert(key('ArrowLeft'));
      verify(c,n,mode);
    }
    for(let n=0;n<c.rows.length;n++){clickMark(n);verify(c,n,mode)}
    assert(key('End'));assert(key('ArrowDown'));assert(key('ArrowUp'));
    tap('return');verify(c,c.focus,mode);
    tap('next');tap(mode?'clean':'noisy');verify(c,c.focus+1,1-mode);
    tap('room'+c.room);verify(c,c.focus,1-mode);
  }
}
console.log('PASS',count,'query/input states across',data.cases.length,'cases. Keyboard, direct selection, focus, scores, timing, outages and accessibility state.');
console.log('Controller tested with a mock DOM. No layout or hardware claims.');
