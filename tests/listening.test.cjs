const test=require('node:test'),assert=require('node:assert/strict'),vm=require('node:vm'),fs=require('node:fs');const context={window:{}};vm.runInNewContext(fs.readFileSync(require('node:path').join(__dirname,'../web/listening.js'),'utf8'),context);const l=context.window.ArrifyListening;
test('remote ownership stays account-session scoped and null sessions stay local',()=>{assert.equal(l.remote(null,'a'),false);assert.equal(l.remote({listening:{owner:'a'}},'a'),false);assert.equal(l.remote({listening:{owner:'b'}},'a'),true)});
test('remote progress extrapolates briefly and never runs through disconnection',()=>{const s={position:10,server_time:100,listening:{seen:99,duration:120,online:true,playing:true,observed:'playing',ack:2,intent:2}};assert.equal(l.position(s,1000,3000),13);assert.equal(l.position(s,1000,60000),18);s.listening.online=false;assert.equal(l.position(s,1000,60000),10);s.listening.online=true;s.listening.ack=1;assert.equal(l.position(s,1000,3000),10)});
test('only a reload restores tab identity; a new or duplicated tab gets its own output identity',()=>{let saved=null,counter=0,type='navigate';Object.assign(context,{navigator:{userAgent:'iPhone',platform:'iPhone'},crypto:{randomUUID:()=>String(++counter).padStart(32,'a')},sessionStorage:{getItem:()=>saved,setItem:(key,value)=>saved=value},performance:{getEntriesByType:()=>[{type}]}});const first=l.device();assert.equal(first.restored,false);type='reload';const reload=l.device();assert.equal(reload.id,first.id);assert.equal(reload.restored,true);type='navigate';const duplicate=l.device();assert.notEqual(duplicate.id,first.id);assert.equal(duplicate.restored,false);context.sessionStorage.getItem=()=>{throw Error('unavailable')};assert.equal(l.device().restored,false)});
test('playback titles show a supplied release year once and keep the original track intact',()=>{
 const title='Everybody Wants to Rule the World',track=Object.freeze({title,release_year:1985});
 assert.equal(l.trackTitle(track),title+' (1985)');
 assert.equal(track.title,title);
 assert.equal(l.trackTitle({...track,title:'  '+title+' '}),title+' (1985)');
 assert.equal(l.trackTitle({...track,title:title+' (1985) '}),title+' (1985) ');
 assert.equal(l.trackTitle({...track,title:title+' (1984) '}),title+' (1984) ');
 assert.equal(l.trackTitle({...track,title:'  '}),'  ');
 assert.equal(l.trackTitle(null),'');
 for(const release_year of [undefined,null,0,1899,new Date().getFullYear()+1,2100,1985.5,'1985','unknown'])
  assert.equal(l.trackTitle({title,release_year,year:2014}),title);
});
