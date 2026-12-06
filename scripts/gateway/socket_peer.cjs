// Independent wire peer from the pinned T3 dependency tree. Only fictional
// credentials and freshly allocated loopback ports are accepted.
const fs = require('node:fs'), path = require('node:path'), http = require('node:http');
const { WebSocket, WebSocketServer } = require(process.env.ORNETIC_WS_MODULE);
const [mode, dir, rawPort, scenario, compression] = process.argv.slice(2);
const model = 'gpt-6.1-sol';
const opts = { serverNoContextTakeover:true, clientNoContextTakeover:true, threshold:0 };
function serve() {
  const server = http.createServer(async(req,res)=>{
    if(req.method!=='POST' || !req.url.endsWith('/responses') || !['Bearer fixture-o1','Bearer fixture-o2'].includes(req.headers.authorization)) {res.writeHead(404);res.end();return;}
    const parts=[];for await(const part of req)parts.push(part);
    const body=JSON.parse(Buffer.concat(parts)), markers=body.input.map(item=>JSON.stringify(item).match(/fixture-(?:turn-(one|two|drop|warm)|((?:assistant)-one))/)?.slice(1).find(Boolean)??'other');
    const id='resp_http_'+(trace.length+1);
    trace.push({http:true,account:req.headers.authorization.slice(-2),markers,previous:body.previous_response_id,model:body.model});save();
    const output=[{type:'message',id:'msg_fixture',role:'assistant',status:'completed',content:[{type:'output_text',text:'fixture-assistant-one',annotations:[]}]}];
    const response={id,object:'response',created_at:1,model,status:'completed',output,usage:{input_tokens:5,output_tokens:1,total_tokens:6}};
    res.writeHead(200,{'Content-Type':'text/event-stream'});
    res.write('data: '+JSON.stringify({type:'response.created',response:{...response,output:[],status:'in_progress'}})+'\n\n',()=>{
      if(markers.at(-1)==='drop'){res.destroy();return;}
      res.end('data: '+JSON.stringify({type:'response.completed',response})+'\n\n');
    });
  });
  const wss = new WebSocketServer({noServer:true,perMessageDeflate:opts,maxPayload:2<<20});
  const trace = [];
  const save = () => {fs.writeFileSync(path.join(dir,'trace.tmp'),JSON.stringify(trace));fs.renameSync(path.join(dir,'trace.tmp'),path.join(dir,'trace.json'));};
  server.on('upgrade',(req,s,head)=>{
    if(!['Bearer fixture-o1','Bearer fixture-o2'].includes(req.headers.authorization) || !req.url.endsWith('/responses')) return s.destroy();
    wss.handleUpgrade(req,s,head,ws=>{
      const row={extension:ws.extensions,account:req.headers.authorization.slice(-2),turns:[]};trace.push(row);save();
      let last;
      ws.on('error',()=>{}); ws.on('close',()=>{row.closed=true;save();});
      ws.on('message',raw=>{
        const turn=JSON.parse(raw.toString()), input=turn.input;
        if(!Array.isArray(input)) throw Error('expected input array');
        const markers=input.map(item=>JSON.stringify(item).match(/fixture-turn-(one|two|drop|hold)/)?.[1] ?? 'other');
        row.turns.push({compressed:ws._receiver._compressed,markers,previous:turn.previous_response_id,model:turn.model});save();
        if(turn.type!=='response.create' || turn.model!==model || input.length!==1 ||
            (last ? turn.previous_response_id!==last : Boolean(turn.previous_response_id))) {
          ws.send(JSON.stringify({type:'error',error:{code:'invalid_input',message:'invalid fixture continuation'}}));return;
        }
        const id='resp_fixture_'+trace.length+'_'+row.turns.length;
        const completed={id,object:'response',created_at:1,model,status:'completed',output:[],usage:{input_tokens:5,output_tokens:1,total_tokens:6}};
        ws.send(JSON.stringify({type:'response.created',response:{...completed,status:'in_progress'}}),{compress:true},()=>{
          if(markers[0]==='hold') return;
          if(markers[0]==='drop') {ws.terminate(); return;}
          ws.send(JSON.stringify({type:'response.completed',response:completed}),{compress:true});
        });
        last=id;
      });
    });
  });
  server.listen(0,'127.0.0.1',()=>{save();fs.writeFileSync(path.join(dir,'ready'),String(server.address().port));});
}
async function client() {
  const port=Number(rawPort); if(!(port>1023 && port<65536 && port!==8317)) throw Error('requires a spare port');
  const ws=new WebSocket('ws://127.0.0.1:'+port+'/v1/responses',{perMessageDeflate:opts,headers:{Authorization:'Bearer fixture-model'}});
  const {once}=require('node:events');
  const timer=setTimeout(()=>{ws.terminate();process.exit(2);},7000);
  try {
    await once(ws,'open');
    if(Boolean(ws.extensions.includes('permessage-deflate'))!==(compression==='on')) throw Error('wrong downstream compression '+ws.extensions);
    const events=[];let notify;
    ws.on('message',raw=>{compressedFrames.push(ws._receiver._compressed);events.push(JSON.parse(raw));notify?.();});
    ws.on('error',()=>notify?.());ws.on('close',()=>notify?.());
    const types=[], compressedFrames=[];
    async function turn(marker,prev) {
      const req={type:'response.create',model,stream:true,input:[{role:'user',content:[{type:'input_text',text:'fixture-turn-'+marker+' '+'x'.repeat(8192)}]}]};
      if(prev) req.previous_response_id=prev;
      if(marker==='warm')req.generate=false;
      const payload=JSON.stringify(req);
      // Fragment the second compressed message at the WebSocket layer.
      if(marker==='two') {ws.send(payload.slice(0,30),{fin:false,compress:true}); ws.send(payload.slice(30),{fin:true,compress:true});}
      else ws.send(payload,{compress:true});
      while(true) {
        if(!events.length) {
          if(ws.readyState===WebSocket.CLOSED) return null;
          await new Promise(resolve=>{notify=resolve;});notify=null;continue;
        }
        const event=events.shift(); types.push(event.type);
        if(marker==='hold' && event.type==='response.created') {
          const pong=once(ws,'pong'); ws.ping('waiting'); const [data]=await pong;
          if(data.toString()!=='waiting')throw Error('wrong pong');
          ws.close(1000);await once(ws,'close');return null;
        }
        if(event.type==='response.completed' || event.type==='response.done')return event.response.id;
        if(event.type==='error' || event.type==='response.failed')return null;
      }
    }
    if(scenario==='pending') {
      await turn('hold');
    } else if(scenario==='orphan') {
      if(await turn('two','resp_unrelated')) throw Error('unbound continuation completed');
    } else {
      const first=await turn(scenario==='warm'?'warm':'one');if(!first)throw Error('first turn did not complete: '+types);
      if(scenario==='warm' && !first.startsWith('resp_prewarm_'))throw Error('wrong prewarm receipt');
      const next=await turn(scenario==='loss'?'drop':'two',first);
      if((scenario==='loss')===Boolean(next))throw Error('wrong terminal state: '+types);
    }
    process.stdout.write(JSON.stringify({types,compressedFrames,extension:ws.extensions}));
  } finally {clearTimeout(timer);ws.terminate();}
}
(mode==='serve' ? Promise.resolve().then(serve) : client()).catch(err=>{console.error(err.message);process.exit(1);});
