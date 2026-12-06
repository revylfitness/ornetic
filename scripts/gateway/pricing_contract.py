#!/usr/bin/env python3
"""Compare Swift estimates to the price lookup and arithmetic compiled from Easy 0.3.120."""
import argparse, hashlib, json, math, os, pathlib, re, sqlite3, subprocess, tempfile
from client_rehearsal import ROOT
USAGE="d4812e0bcc818d16958c0c9a3e9f3ef163503147228ac1828e6cde50e04e8f82"
CATALOG="301c14e1175c759084b06fd19406e74c08f7bc0ee88578f5ff2e8c840cb56411"

def trusted(path,sha):
    data=path.read_bytes()
    if hashlib.sha256(data).hexdigest()!=sha:raise ValueError("Wrong Easy reference: "+path.name)
    return data.decode()

def compare(source):
    rust=trusted(source/"src-tauri/src/usage.rs",USAGE)
    pricejson=json.loads(trusted(source/"src-tauri/resources/model_prices.json",CATALOG))
    def definition(name,kind="fn"):
        m=re.search(r"^(?:pub\(crate\) )?"+kind+" "+name+r"(?:[<'( {]).*?^}",rust,re.M|re.S)
        if not m:raise ValueError("Missing pinned function: "+name)
        return m[0]
    def rate(values,src="builtin",configured=(True,True)):
        a,b,c,d=values
        return ('ModelPrice{prompt:%sf64,completion:%sf64,cache_read:%sf64,cache_creation:%sf64,prompt_configured:%s,completion_configured:%s,source:%s.into()}'
                %(a,b,c,d,str(bool(configured[0])).lower(),str(bool(configured[1])).lower(),json.dumps(src)))
    def insert(name,val):return 'prices.insert('+json.dumps(name)+'.into(),'+val+');'
    builtins=[insert(n,rate([p.get(k,0) for k in ("inputPer1M","outputPer1M","cacheReadPer1M","cacheCreationPer1M")])) for n,p in pricejson["models"].items()]
    overrides=[("local-model",(2,9,0.5,3),"manual",(1,1)),("gpt-6-sol",(150,170,8,9),"manual",(1,1)),
        ("gpt-5.5",(0,0,0.5,2),"models.dev",(0,0)),("gpt-6-luna",(0,0,0,0),"models.dev",(1,1)),
        ("gpt-5.6",(900,900,900,900),"litellm",(1,1)),("org/custom",(1,2,0.1,0),"manual",(1,1))]
    cases=[("gpt-6-sol","","","priority","codex",272000),("gpt-6-sol","","fast","","codex",272001),
           ("gpt-5.5","","","priority","openai",272000),("gpt-5.5","","priority","","codex",272001),
           ("grok-4.7","","priority","","xai",200000),("grok-4.7","","priority","","xai",200001),
           ("gpt-5.6","","batch","","codex",272001),("gpt-6-luna","","","","openai",150),
           ("unknown-model","local-model","","flex","openai",400),("MODELS/GPT-6-SOL","","","","codex",300),
           ("CUSTOM","","","","openai",10),("unpriced","","","","openai",50)]
    with tempfile.TemporaryDirectory(prefix="ornetic-price-contract-") as folder:
        root=pathlib.Path(folder).resolve(); vault=root/"ornetic-vault";vault.mkdir(mode=0o700);easy=vault/"easy"
        for name in ("accounts","cpa-core","usage-records"): (easy/name).mkdir(parents=True)
        keys=["fictional-case-"+str(i) for i in range(len(cases))]
        conf={"config-version":8,"server":{"host":"127.0.0.1","port":17454},"management":{"secret-key":"fictional-management","disable-control-panel":True},"oauth":{"auth-dir":"../accounts"},"access":{"api-keys":keys}}
        (easy/"cpa-core/config.yaml").write_text(json.dumps(conf));b=vault/"bindings.json";b.write_text("[]");b.chmod(0o600)
        db=sqlite3.connect(easy/"usage-records/usage.db")
        groups=[]
        try:
            db.executescript("""CREATE TABLE usage_events(api_key_hash TEXT,api_group_key TEXT,model TEXT,alias TEXT,service_tier TEXT,response_service_tier TEXT,provider TEXT,executor_type TEXT,auth_type TEXT,input_tokens INTEGER,output_tokens INTEGER,cache_read_tokens INTEGER,cache_creation_tokens INTEGER,total_tokens INTEGER,reasoning_tokens INTEGER,failed INTEGER,canceled INTEGER);
              CREATE TABLE usage_inbox(status TEXT);
              CREATE TABLE model_prices(model TEXT PRIMARY KEY,prompt_per_1m REAL,completion_per_1m REAL,cache_read_per_1m REAL,cache_creation_per_1m REAL,prompt_configured INTEGER,completion_configured INTEGER,source TEXT);""")
            db.executemany("insert into model_prices values(?,?,?,?,?,?,?,?)",[(n,*r,*cfg,s) for n,r,s,cfg in overrides])
            for i,(model,alias,tier,returned,provider,inp) in enumerate(cases):
                key=hashlib.sha256(keys[i].encode()).hexdigest();out=100+i;cr=4;cw=3
                db.execute("insert into usage_events values(?,?,?,?,?,?,?,'','',?,?,?,?,?,0,0,0)",(key,key,model,alias,tier,returned,provider,inp,out,cr,cw,inp+out))
                # Bucket the individual synthetic event according to the pinned SQL predicates.
                long=inp>272000 or (inp>200000 and model=="grok-4.7")
                counts=[inp,out,cr,cw]; fields=",".join(k+":"+str(n) for k,n in zip(("input","output","cache_read","cache_creation","long_input","long_output","long_cache_read","long_cache_creation"),counts+(counts if long else [0]*4)))
                names=",".join(k+":"+json.dumps(v)+".into()" for k,v in zip(("model","alias","service_tier","response_service_tier","provider"),(model,alias,tier,returned,provider)))
                groups.append('UsageCostGroup{'+names+',executor_type:"".into(),auth_type:"".into(),requests:1,total_tokens:0,tokens:CostTokens{'+fields+'}}')
            db.commit()
        finally:db.close()
        code=['use std::{collections::HashMap,sync::OnceLock};','const TOKENS_PER_PRICE_UNIT:f64=1000000.;',
              '#[derive(Clone)] struct ModelPrice{prompt:f64,completion:f64,cache_read:f64,cache_creation:f64,prompt_configured:bool,completion_configured:bool,source:String}',
              definition("CostTokens","struct"),definition("UsageCostGroup","struct"),
              'fn cached_bundled_model_prices()->Result<&\'static HashMap<String,ModelPrice>,()>{static MAP:OnceLock<HashMap<String,ModelPrice>>=OnceLock::new();Ok(MAP.get_or_init(||{let mut prices=HashMap::new();',*builtins,'prices}))}']
        code += [definition(n) for n in ("sum_usage_cost","cost_for_price","cost_for_token_segment","find_model_price","find_exact_model_price","resolve_model_price","official_model_price","enriched_model_price","is_model_family","service_tier_multiplier","canonical_model_tail","normalized_model_tail")]
        code += ['fn main(){let mut prices=cached_bundled_model_prices().unwrap().clone();',*[insert(n,rate(r,s,cfg)) for n,r,s,cfg in overrides if s!="litellm"],
                 'for g in ['+",".join(groups)+'] {let (amount,n)=sum_usage_cost(&[g],&prices);println!("{} {}",amount,n);}}']
        rs=root/"prices.rs";rs.write_text("\n".join(code));exe=root/"oracle"
        subprocess.run(["rustc","-Awarnings","--edition=2024",rs,"-o",exe],check=True)
        oracle=subprocess.check_output(["/usr/bin/sandbox-exec","-p","(version 1)(allow default)(deny network*)",exe],text=True).splitlines()
        lab=ROOT/".build/debug/GatewayLab";subprocess.run([lab,"stage-only",vault],check=True)
        report=json.loads(subprocess.check_output([lab,"history-groups",vault]))
        groups={g["id"]:g for g in report["report"]["groups"]}
        assert len(oracle)==len(cases)==len(groups)
        for i,(line,identity) in enumerate(zip(oracle,report["order"])):
            amount,n=line.split();actual=groups[identity]
            assert actual["priced"]==int(n) and math.isclose(actual["estimatedUSD"],float(amount),rel_tol=1e-12,abs_tol=1e-12),(i,actual,line)
        print("PASS 12 per-key price estimates match the pinned Easy Rust engine: bundled/manual precedence, aliases, free and unpriced, cache, tiers, and both context boundaries.")
if __name__=="__main__":
    p=argparse.ArgumentParser();p.add_argument("source",type=pathlib.Path);compare(p.parse_args().source.resolve())
