import webpush from "npm:web-push@3.6.7";
import {createClient} from "npm:@supabase/supabase-js@2.49.8";
const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {auth:{persistSession:false}});
Deno.serve(async request => {
 const token = request.headers.get("x-bc-dispatch");
 if (request.method !== "POST" || !token || !/^[a-f0-9-]{36}$/.test(token)) return new Response(null,{status:403});
 const config = await db.from("bc_push_config").select("public_key,private_key").eq("dispatcher",token).maybeSingle();
 if (config.error || !config.data) return new Response(null,{status:403});
 if (!config.data.public_key) {
  const keys = webpush.generateVAPIDKeys();
  const saved = await db.from("bc_push_config").update({public_key:keys.publicKey,private_key:keys.privateKey}).eq("dispatcher",token).is("public_key",null);
  return new Response(null,{status:saved.error?500:204});
 }
 const jobs = await db.rpc("bc_push_claim");
 if (jobs.error) return new Response(null,{status:500});
 const vapidDetails={subject:"https://slavishj.github.io/Beainchain/", publicKey:config.data.public_key,privateKey:config.data.private_key};
 await Promise.all(jobs.data.map(async job=>{
  const changed=Object.keys(job.items).filter(k=>job.previous[k]?.[0]!==job.items[k][0]);
  const count=Object.values(job.items).reduce((sum:number,row:any)=>sum+Number(row[1]),0);
  const device=()=>db.from("bc_push_devices");
  if(changed.length){
   const selected=changed.find(key=>key.startsWith("nudge:"))||changed[0];
   const [kind,target]=selected.split(":");
   const title=kind==="nudge"?"Your friend nudged you in BrainChain":changed.length>1?"BrainChain updates":kind==="turn"?"Your turn in BrainChain":"New BrainChain message";
   const payload=JSON.stringify({title,kind,target,count,tag:"brainchain-"+selected});
   try {
    const outgoing=webpush.generateRequestDetails(job.sub,payload,{vapidDetails,TTL:3600,urgency:"high"});
    const response=await fetch(outgoing.endpoint,{method:"POST",headers:outgoing.headers,body:outgoing.body,redirect:"error",signal:AbortSignal.timeout(12000)});
    if(response.status===404||response.status===410){await device().delete().eq("id",job.device).eq("lease",job.claim);return;}
    if(!response.ok)return;
   } catch {return;}
  }
  await device().update({baseline:job.items,lease:null,due:new Date().toISOString()}).eq("id",job.device).eq("lease",job.claim);
 }));
 const resendKey=Deno.env.get("RESEND_API_KEY");
 const emailFrom=Deno.env.get("EMAIL_FROM");
 try {
  await db.from("bc_turn_email_config").update({configured:Boolean(resendKey&&emailFrom)}).eq("id",true);
  if(resendKey&&emailFrom){
   const claimed=await db.rpc("bc_turn_email_claim");
   if(!claimed.error){
    await Promise.all(claimed.data.map(async job=>{
     const link=`https://slavishj.github.io/Beainchain/online.html?c=${encodeURIComponent(job.game_code)}`;
     let delivered=false;
     try {
      const response=await fetch("https://api.resend.com/emails",{
       method:"POST",
       headers:{"Authorization":`Bearer ${resendKey}`,"Content-Type":"application/json"},
       body:JSON.stringify({
        from:emailFrom,
        to:[job.recipient_email],
        subject:"Your turn in BrainChain",
        text:`Your opponent has completed their turn. It’s your turn in BrainChain. Open your game: ${link}\n\nYou can turn off email turn alerts in your BrainChain profile.`,
        html:`<p>Your opponent has completed their turn. It’s your turn in BrainChain.</p><p><a href="${link}">Open your game</a></p><p>You can turn off email turn alerts in your BrainChain profile.</p>`
       }),
       signal:AbortSignal.timeout(12000)
      });
      delivered=response.ok;
     } catch {}
     await db.rpc("bc_turn_email_finish",{p_job:job.job_id,p_lease:job.lease,p_success:delivered});
    }));
   }
  }
 } catch {}
 return new Response(null,{status:204});
});
