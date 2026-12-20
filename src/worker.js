const SUPABASE='https://vmdnzgtbrqjvgnmpnajr.supabase.co';
const PAYMENTS='https://api.mercadopago.com/v1/payments';
function database(env,path,options={}){
  const key=env.SUPABASE_SERVICE_ROLE_KEY;
  const headers={apikey:key,'Content-Type':'application/json',...options.headers};
  if(!key.startsWith('sb_secret_'))headers.Authorization='Bearer '+key;
  return fetch(SUPABASE+'/rest/v1/'+path,{...options,headers});
}
function matchesPayment(order,p){
  return /^\d+$/.test(String(p.id))&&p.external_reference===order.id&&
    Math.round(p.transaction_amount*100)===Number(order.amount_cents)&&
    p.payment_method_id==='pix'&&p.currency_id==='BRL'&&
    (!order.payment_ref||String(p.id)===order.payment_ref);
}
function providerCents(value){
  return typeof value==='number'&&Number.isFinite(value)&&value>=0&&Number.isSafeInteger(Math.round(value*100))
    ?Math.round(value*100):null;
}
function providerFee(p){
  if(!Array.isArray(p.fee_details))return null;
  const values=p.fee_details.filter(fee=>fee.type==='mercadopago_fee').map(fee=>providerCents(fee.amount));
  return values.length&&values.every(value=>value!==null)?values.reduce((a,b)=>a+b,0):null;
}
function terminalPayment(p){
  return ['cancelled','rejected','expired','refunded','charged_back'].includes(p.status);
}
async function syncLoyaltyPayment(env,order,p){
 if(!(Number(order.loyalty_rate)>0||Number(order.loyalty_credit_cents)>0))return;
 if(!['approved','refunded','charged_back','in_mediation'].includes(p.status))return;
 if(!matchesPayment(order,p))throw Error('loyalty payment mismatch');
 let refunded=providerCents(p.transaction_amount_refunded);
 // Refuse to issue credit without an explicit zero refund amount. Terminal refund/dispute status still blocks rewards if the exact amount is missing.
 if(refunded===null){if(p.status==='approved')return;refunded=0}
 const r=await database(env,'rpc/nexora_sync_loyalty_payment',{method:'POST',body:JSON.stringify({p_order:order.id,p_reference:String(p.id),p_amount:Number(order.amount_cents),p_status:p.status,p_refunded:refunded})});
 if(!r.ok)throw Error('loyalty reconciliation failed');
}
async function reconcileLoyalty(env){
 if(!env.MP_ACCESS_TOKEN||!env.SUPABASE_SERVICE_ROLE_KEY)return;
 const r=await database(env,'nexora_orders?select=id,amount_cents,payment_ref,status,loyalty_rate,loyalty_credit_cents&status=in.(paid,delivered)&payment_ref=not.is.null&loyalty_full_refund=eq.false&or=(loyalty_rate.gt.0,loyalty_credit_cents.gt.0)&order=loyalty_checked_at.asc.nullsfirst,id.asc&limit=8');
 if(!r.ok)throw Error('load loyalty payments failed');
 const outcomes=await Promise.allSettled((await r.json()).map(async order=>{
  if(!/^\d+$/.test(order.payment_ref))throw Error('invalid loyalty payment reference');
  // Rotate unsuccessful checks too, allowing all eligible orders to be revisited.
  const mark=await database(env,'nexora_orders?id=eq.'+order.id,{method:'PATCH',body:JSON.stringify({loyalty_checked_at:new Date().toISOString()})});
  if(!mark.ok)throw Error('mark loyalty check failed');
  const response=await readProviderPayment(env,order.payment_ref);if(!response.ok)throw Error('loyalty payment unavailable');
  await syncLoyaltyPayment(env,order,await response.json());
 }));
 if(outcomes.some(o=>o.status==='rejected'))console.warn('Nexora: loyalty payment checks pending');
}
async function persistPayment(env,order,p,checkedAt){
  if(!matchesPayment(order,p))throw Error('payment mismatch');
  if(p.status==='approved'){
    if(!Number.isFinite(Date.parse(p.date_approved)))throw Error('approval date missing');
    const r=await database(env,'rpc/nexora_record_pix_financial',{method:'POST',body:JSON.stringify({
      p_order:order.id,p_reference:String(p.id),p_amount:Number(order.amount_cents),p_paid_at:p.date_approved,p_fee:providerFee(p),p_net:providerCents(p.transaction_details?.net_received_amount)
    })});
    if(!r.ok)throw Error('record sale failed');
    try{await syncLoyaltyPayment(env,order,p)}catch{console.warn('Nexora: loyalty check will be retried')}
    return;
  }
  if(order.status!=='pending'){await syncLoyaltyPayment(env,order,p);return;}
  if(order.payment_ref&&!terminalPayment(p)&&!checkedAt)return;
  const r=await database(env,'nexora_orders?id=eq.'+order.id+'&status=eq.pending',{
    method:'PATCH',body:JSON.stringify({payment_ref:String(p.id),...(checkedAt?{pix_checked_at:checkedAt}:{}),...(terminalPayment(p)?{status:'cancelled'}:{})})
  });
  if(!r.ok)throw Error('record payment failed');
}
function readProviderPayment(env,id){
  return fetch(PAYMENTS+'/'+id,{headers:{Authorization:'Bearer '+env.MP_ACCESS_TOKEN},signal:AbortSignal.timeout(10000)});
}
async function reconcilePayments(env){
  if(!env.MP_ACCESS_TOKEN||!env.SUPABASE_SERVICE_ROLE_KEY)return;
  const list=await database(env,'nexora_orders?select=id,amount_cents,payment_ref,status&status=eq.pending&payment_ref=not.is.null&order=pix_checked_at.asc.nullsfirst,created_at.asc,id.asc&limit=12');
  if(!list.ok)throw Error('load pending payments failed');
  const checkedAt=new Date().toISOString();
  const orphanCutoff=new Date(Date.now()-40*60000).toISOString();
  const orphanList=await database(env,'nexora_orders?select=id,amount_cents,payment_ref,status&status=eq.pending&payment_ref=is.null&inventory_managed=eq.true&created_at=lt.'+encodeURIComponent(orphanCutoff)+'&order=pix_checked_at.asc.nullsfirst,created_at.asc,id.asc&limit=3');
  const orphans=orphanList.ok?await orphanList.json():[];
  const outcomes=await Promise.allSettled([...await list.json(),...orphans].map(async order=>{
    const mark=await database(env,'nexora_orders?id=eq.'+order.id+'&status=eq.pending',{method:'PATCH',body:JSON.stringify({pix_checked_at:checkedAt})});
    if(!mark.ok)throw Error('mark payment checked failed');
    if(!order.payment_ref){
      const search=await fetch(PAYMENTS+'/search?limit=10&external_reference='+encodeURIComponent(order.id),{
        headers:{Authorization:'Bearer '+env.MP_ACCESS_TOKEN},signal:AbortSignal.timeout(10000)
      });
      if(!search.ok)throw Error('orphan payment search unavailable');
      const data=await search.json();
      if(!Array.isArray(data.results)||!Number.isInteger(data.paging?.total))throw Error('unexpected payment search response');
      const candidates=data.results.filter(p=>matchesPayment(order,p));
      const payment=candidates.find(p=>p.status==='approved')||candidates.find(p=>!terminalPayment(p))||candidates[0];
      if(payment){await persistPayment(env,order,payment);return}
      if(data.paging.total!==0)throw Error('payment search mismatch');
      const expired=await database(env,'nexora_orders?id=eq.'+order.id+'&status=eq.pending&payment_ref=is.null',{
        method:'PATCH',body:JSON.stringify({status:'cancelled'})
      });
      if(!expired.ok)throw Error('orphan expiration failed');
      return;
    }
    if(!/^\d+$/.test(order.payment_ref))throw Error('invalid payment reference');
    const response=await readProviderPayment(env,order.payment_ref);
    if(!response.ok)throw Error('provider status unavailable');
    await persistPayment(env,order,await response.json());
  }));
  const failures=outcomes.filter(x=>x.status==='rejected').length;
  if(failures)console.warn('Pix reconciliation failed for',failures,'order(s)');
}
async function paymentWebhook(request,env,url){
  if(request.method!=='POST')return new Response(null,{status:405});
  if(!env.MP_WEBHOOK_SECRET||!env.MP_ACCESS_TOKEN||!env.SUPABASE_SERVICE_ROLE_KEY)return new Response(null,{status:503});
  const id=url.searchParams.get('data.id');
  const requestId=request.headers.get('x-request-id');
  const sig=Object.fromEntries((request.headers.get('x-signature')||'').split(',').map(value=>value.trim().split('=')));
  if(!/^\d+$/.test(id||'')||!requestId||!/^\d{10,13}$/.test(sig.ts||'')||!/^[a-f0-9]{64}$/i.test(sig.v1||''))return new Response(null,{status:401});
  const encoder=new TextEncoder();
  const key=await crypto.subtle.importKey('raw',encoder.encode(env.MP_WEBHOOK_SECRET),{name:'HMAC',hash:'SHA-256'},false,['verify']);
  const signature=Uint8Array.from(sig.v1.match(/../g),value=>parseInt(value,16));
  const manifest=encoder.encode('id:'+id+';request-id:'+requestId+';ts:'+sig.ts+';');
  if(!await crypto.subtle.verify('HMAC',key,signature,manifest))return new Response(null,{status:401});
  const response=await readProviderPayment(env,id);
  if(!response.ok)return new Response(null,{status:503});
  const p=await response.json();
  if(String(p.id)!==id||!UUID.test(p.external_reference||'')||p.payment_method_id!=='pix')return new Response(null,{status:204});
  const result=await database(env,'nexora_orders?select=id,amount_cents,payment_ref,status,loyalty_rate,loyalty_credit_cents&id=eq.'+p.external_reference);
  if(!result.ok)return new Response(null,{status:503});
  const [order]=await result.json();
  if(order&&matchesPayment(order,p)&&['pending','paid','delivered'].includes(order.status))await persistPayment(env,order,p);
  return new Response(null,{status:204});
}
const UUID=/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
async function pix(request,env){const base='https://vmdnzgtbrqjvgnmpnajr.supabase.co';const key=env.SUPABASE_SERVICE_ROLE_KEY;const token=request.headers.get('Authorization');if(!token?.startsWith('Bearer ')||!key||!env.MP_ACCESS_TOKEN)return Response.json({error:'Não autorizado ou indisponível'},{status:401});const auth=await fetch(base+'/auth/v1/user',{headers:{apikey:key,Authorization:token}});if(!auth.ok)return Response.json({error:'Sessão inválida'},{status:401});const user=await auth.json();let b;try{b=await request.json()}catch{return Response.json({error:'Solicitação inválida'},{status:400})}if(!b||typeof b!=='object'||![undefined,'status','cancel'].includes(b.action))return Response.json({error:'Ação inválida'},{status:400});const cpf=String(b.cpf||'').replace(/\D/g,'');let valid=cpf.length===11&&!/^(\d)\1{10}$/.test(cpf);for(let n=9;n<=10&&valid;n++){let sum=0;for(let i=0;i<n;i++)sum+=Number(cpf[i])*(n+1-i);valid=(sum*10%11)%10===Number(cpf[n])}const uuid=/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;const ids=Array.isArray(b.ids)?[...new Set(b.ids.map(id=>typeof id==='string'?id.toLowerCase():id))].sort():[];
if(!uuid.test(b.orderId||'')||(!b.action&&(!valid||!ids.length||ids.length>20||!ids.every(x=>typeof x==='string'&&uuid.test(x))||!user.email)))return Response.json({error:'Dados inválidos'},{status:400});
const couponCode=typeof b.coupon==='string'?b.coupon.trim().toUpperCase():'';
const loyaltyRequested=b.useCredit===true;
if(!b.action&&couponCode&&!/^[A-Z0-9][A-Z0-9_-]{2,39}$/.test(couponCode))return Response.json({error:'Formato de cupom inválido.'},{status:400});
const db=(path,options)=>database(env,path,options);
const cartKey=ids.join(',');
const findPending=async()=>{
  const r=await db('nexora_orders?user_id=eq.'+user.id+'&status=eq.pending&pix_cart_key=eq.'+encodeURIComponent(cartKey)+'&select=*');
  if(!r.ok)throw Error('pending cart lookup failed');
  return (await r.json())[0];
};
let q=await db('nexora_orders?id=eq.'+b.orderId+'&user_id=eq.'+user.id+'&select=*');
if(!q.ok)throw Error('order lookup failed');
let order=(await q.json())[0];
if(!order&&b.action)return Response.json({error:'Pedido não encontrado'},{status:404});
if(!order)order=await findPending();
if(!order){
  q=await db('nexora_promotions?select=id,title,price_cents,option_label,parent_id&active=eq.true&kind=eq.ad&id=in.('+ids.join(',')+')');
  if(!q.ok)throw Error('catalog lookup failed');
  const items=await q.json();
  if(items.length!==ids.length||items.some(x=>!Number.isSafeInteger(x.price_cents)||x.price_cents<=0))return Response.json({error:'Produto indisponível'},{status:400});
  const parents=[...new Set(items.map(x=>x.parent_id).filter(Boolean))];
  const names=new Map();
  if(parents.length){
    const res=await db('nexora_promotions?select=id,title&kind=eq.ad&active=eq.true&id=in.('+parents.join(',')+')');
    if(!res.ok)throw Error('parent lookup failed');
    for(const row of await res.json())names.set(row.id,row.title);
    if(names.size!==parents.length)return Response.json({error:'Anúncio indisponível'},{status:400});
  }
  for(const item of items){
    if(item.parent_id)item.title=names.get(item.parent_id)+' · '+item.title;
    else if(item.option_label)item.title+=' · '+item.option_label;
    delete item.option_label;
  }
  const amount=items.reduce((sum,item)=>sum+item.price_cents,0);
  q=await db('nexora_orders',{method:'POST',headers:{Prefer:'return=representation'},body:JSON.stringify({
    id:b.orderId,user_id:user.id,items,amount_cents:amount,status:'pending',pix_cart_key:cartKey,coupon_code:couponCode||null,...(loyaltyRequested?{loyalty_requested:true}:{})
  })});
  if(q.ok)order=(await q.json())[0];
  else if(q.status===409)order=await findPending();
  else{
    const details=await q.json().catch(()=>null);
    const messages={
      nexora_stock_unavailable:'Um produto do carrinho ficou sem estoque. Volte ao carrinho e atualize os itens.',
      nexora_coupon_invalid:'Cupom inválido, pausado, agendado ou vencido.',
      nexora_coupon_first_purchase:'Este cupom é exclusivo para a primeira compra. Cancele outro Pix pendente antes de tentar novamente.',
      nexora_coupon_limit:'Este cupom atingiu o limite de utilizações.',
      nexora_coupon_total:'Este cupom não pode ser aplicado ao valor do carrinho.',
      nexora_loyalty_disabled:'O uso de créditos está desativado.',
      nexora_loyalty_unavailable:'Não há saldo utilizável para este carrinho.'
    };
    if(!Object.hasOwn(messages,details?.message))throw Error('order create failed');
    order=await findPending();
    if(!order)return Response.json({error:messages[details.message]},{status:409});
  }
  if(!order)return Response.json({error:'Este pedido já foi iniciado. Tente novamente para consultar o Pix.'},{status:409});
}
if(order.status==='pending'&&!b.action&&((order.coupon_code||'')!==couponCode||!!order.loyalty_requested!==loyaltyRequested))return Response.json({error:'Já existe um Pix para este carrinho com outro desconto. Retome ou cancele o Pix existente antes de trocar o cupom.',orderId:order.id,couponConflict:true},{status:409});
if(order.status!=='pending'){
  const status=order.status==='paid'||order.status==='delivered'?'approved':order.status;
  return Response.json({orderId:order.id,status,amountCents:order.amount_cents,coupon:order.coupon_code,discountCents:order.discount_cents,creditCents:order.loyalty_credit_cents||0},{headers:{'Cache-Control':'no-store'}});
}
if(b.action&&!order.payment_ref)return Response.json({error:'Pix ainda não registrado. Volte à identificação para retomar a solicitação.'},{status:409});
if(order.inventory_managed&&!order.payment_ref&&Date.now()-Date.parse(order.created_at)>30*60000){
  return Response.json({error:'A reserva está sendo encerrada. Aguarde a atualização e tente novamente.'},{status:409});
}
const paymentUrl='https://api.mercadopago.com/v1/payments'+(order.payment_ref?'/'+encodeURIComponent(order.payment_ref):'');
const mpHeaders={Authorization:'Bearer '+env.MP_ACCESS_TOKEN,'Content-Type':'application/json','X-Idempotency-Key':order.id};
const readPayment=()=>fetch(paymentUrl,{headers:mpHeaders});
let mp=order.payment_ref?await readPayment():await fetch(paymentUrl,{
  method:'POST',headers:mpHeaders,signal:AbortSignal.timeout(15000),
  body:JSON.stringify({transaction_amount:order.amount_cents/100,description:'Nexora Digital',payment_method_id:'pix',external_reference:order.id,payer:{email:user.email,identification:{type:'CPF',number:cpf}}})
});
if(!mp.ok)return Response.json({error:'Mercado Pago não aceitou a solicitação'},{status:502});
let p=await mp.json();
if(!matchesPayment(order,p))throw Error('payment mismatch');
if(b.action==='cancel'&&['pending','in_process','authorized','in_mediation'].includes(p.status)){
  mp=await fetch(paymentUrl,{method:'PUT',headers:mpHeaders,body:JSON.stringify({status:'cancelled'})});
  if(!mp.ok)mp=await readPayment();
  if(!mp.ok)return Response.json({error:'Não foi possível confirmar o cancelamento.'},{status:502});
  p=await mp.json();
  if(!matchesPayment(order,p))throw Error('payment mismatch');
}
await persistPayment(env,order,p);
const t=p.point_of_interaction?.transaction_data;return Response.json({orderId:order.id,status:p.status,statusDetail:p.status_detail,amountCents:order.amount_cents,coupon:order.coupon_code,discountCents:order.discount_cents,creditCents:order.loyalty_credit_cents||0,items:order.items,serverTime:Date.now(),qrCode:t?.qr_code,qrImage:t?.qr_code_base64,expires:p.date_of_expiration},{headers:{'Cache-Control':'no-store'}})}
function orderEmailPayload(env,job){
  const delivered=job.event_kind==='delivered';
  const title=delivered?'Pedido entregue':'Pagamento confirmado';
  const order=job.order_ref.slice(0,8);
  const amount=new Intl.NumberFormat('pt-BR',{style:'currency',currency:'BRL'}).format(job.cents/100);
  const body=delivered?'Seu pedido foi marcado como entregue. Confira a conversa e avalie a compra em Chat de compra.':'Recebemos seu pagamento de '+amount+'. Acesse Chat de compra para combinar a entrega com o atendimento.';
  const url='https://nexoradigitaloficial.gpzinntvoficial.workers.dev/';
 return {
    sender:{email:env.BREVO_SENDER_EMAIL,name:'Nexora Digital'},to:[{email:job.recipient}],
    subject:title+' · pedido #'+order+' | Nexora Digital',
    textContent:title+' · Pedido #'+order+'\n\n'+body+'\n\nAcessar loja: '+url+'\n\nNexora Digital',
    htmlContent:'<div style="font:16px/1.6 Arial,sans-serif;color:#152136;max-width:520px;margin:auto;padding:24px"><b>NEXORA DIGITAL</b><h1 style="font-size:24px">'+title+'</h1><p>Pedido #'+order+'</p><p>'+body+'</p><p><a href="'+url+'" style="display:inline-block;padding:10px 18px;background:#72f5cd;color:#10202a;border-radius:10px;text-decoration:none">Acessar a loja</a></p></div>',
    headers:{idempotencyKey:job.job},tags:['nexora-'+job.event_kind]
   };
}
async function sendOrderEmails(env){
 if(!env.BREVO_API_KEY||!env.BREVO_SENDER_EMAIL||!env.SUPABASE_SERVICE_ROLE_KEY)return;
 const invoke=(method,data)=>database(env,'rpc/'+method,{method:'POST',body:JSON.stringify(data)});
 const batch=await invoke('nexora_take_mail',{});
 if(!batch.ok)throw Error('Falha ao consultar a fila de e-mail');
 const jobs=await batch.json();
 await Promise.all(jobs.map(async job=>{
  let code=0;
  try{
   const res=await fetch('https://api.brevo.com/v3/smtp/email',{method:'POST',signal:AbortSignal.timeout(12000),headers:{accept:'application/json','content-type':'application/json','api-key':env.BREVO_API_KEY},body:JSON.stringify(orderEmailPayload(env,job))});
   code=res.status;
   if(code===400){const err=await res.json().catch(()=>({}));if(err.code==='duplicate_parameter'&&/idempotenc/i.test(err.message||''))code=208}
   else await res.body?.cancel();
  }catch{}
  const saved=await invoke('nexora_finish_mail',{job:job.job,code});
  if(!saved.ok)throw Error('Falha ao atualizar fila de e-mail');
  if(code<200||code>=300)console.warn('Nexora: e-mail pendente',code);
 }));
}
export default {scheduled(_event,env,ctx){ctx.waitUntil(reconcilePayments(env));ctx.waitUntil(reconcileLoyalty(env));ctx.waitUntil(sendOrderEmails(env))},async fetch(request,env){const url=new URL(request.url);if(url.pathname==='/api/payment/webhook'){try{return await paymentWebhook(request,env,url)}catch{return new Response(null,{status:503})}}if(url.pathname==='/api/payment/pix'&&request.method==='POST'){try{return await pix(request,env)}catch{return Response.json({error:'Pagamento temporariamente indisponível'},{status:503})}}if(url.pathname==='/api/payment/config'){if(request.method!=='GET')return new Response(null,{status:405});let verified=false,validationStatus='not_configured';if(env.MP_ACCESS_TOKEN){try{const r=await fetch('https://api.mercadopago.com/users/me',{headers:{Authorization:'Bearer '+env.MP_ACCESS_TOKEN}});verified=r.ok;validationStatus=r.status;await r.body?.cancel()}catch{validationStatus='connection_error'}}let databaseVerified=false,databaseStatus='not_configured';if(env.SUPABASE_SERVICE_ROLE_KEY){try{const k=env.SUPABASE_SERVICE_ROLE_KEY;const headers={apikey:k};if(!k.startsWith('sb_secret_'))headers.Authorization='Bearer '+k;const db=await fetch('https://vmdnzgtbrqjvgnmpnajr.supabase.co/rest/v1/nexora_orders?select=id&limit=0',{headers});databaseVerified=db.ok;databaseStatus=db.status;await db.body?.cancel()}catch{databaseStatus='connection_error'}}return Response.json({configured:Boolean(env.MP_ACCESS_TOKEN),verified,validationStatus,databaseVerified,databaseStatus,checkoutAvailable:false},{headers:{'Cache-Control':'no-store'}})}if(url.pathname.startsWith('/api/'))return Response.json({error:'Endpoint indisponível'},{status:404});return env.ASSETS.fetch(request)}};