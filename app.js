const cats=["الكل","مطاعم","سوبر ماركت","صيدليات","حلويات","كافيهات"];
let active="الكل";
const $=id=>document.getElementById(id);
const clientReady = !!(window.supabase && window.WASSALNI_SUPABASE_URL && window.WASSALNI_SUPABASE_KEY);
const db = clientReady ? window.supabase.createClient(window.WASSALNI_SUPABASE_URL,window.WASSALNI_SUPABASE_KEY) : null;
function toast(t){$("toast").textContent=t;$("toast").style.display="block";setTimeout(()=>$("toast").style.display="none",3500)}
function escapeHtml(s){return String(s||"").replace(/[&<>"']/g,c=>({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[c]))}
function renderCats(){ $("categories").innerHTML=cats.map(c=>`<button class="${c===active?'active':''}" data-cat="${c}">${c}</button>`).join("");document.querySelectorAll("[data-cat]").forEach(b=>b.onclick=()=>{active=b.dataset.cat;renderCats();renderShops()})}
let shopRows=[];
async function renderShops(){
 const q=$("search").value.trim();
 const rows=shopRows.filter(x=>(active==="الكل"||x.category===active)&&(!q||x.name.includes(q)||(x.category||"").includes(q)));
 $("shops").innerHTML=rows.map(x=>`<article class="shop"><span class="emoji">🛍️</span><b>${escapeHtml(x.name)}</b><small>${escapeHtml(x.category||"محل")}</small></article>`).join("")||'<p class="muted">لا توجد محلات مضافة حاليًا. يمكن للإدارة إضافتها من قاعدة البيانات.</p>';
}
async function loadShops(){
 if(!db){$("shops").innerHTML='<p class="muted">تعذر تحميل مكتبة الاتصال.</p>';return}
 const {data,error}=await db.from("shops").select("id,name,category").eq("is_active",true).order("name");
 if(error){$("shops").innerHTML='<p class="muted">تعذر تحميل المحلات حاليًا.</p>';return}
 shopRows=data||[];renderShops();
}
async function currentUser(){if(!db)return null;const {data}=await db.auth.getSession();return data.session?.user||null}
async function updateAuth(){
 const u=await currentUser();
 $("authState").textContent=u?`مسجل الدخول: ${u.email}`:"سجّل الدخول أولًا لإرسال طلب محفوظ في قاعدة البيانات.";
 $("logout").hidden=!u;$("signup").hidden=!!u;$("login").hidden=!!u;
 if(u) await loadOrders();
}
async function signUp(){
 if(!db){toast("إعداد الاتصال غير جاهز.");return}
 const email=$("email").value.trim(),password=$("password").value;
 if(!email||password.length<6){toast("اكتب بريدًا صحيحًا وكلمة مرور 6 أحرف على الأقل.");return}
 const {data,error}=await db.auth.signUp({email,password});
 if(error){toast(error.message);return}
 if(data.user){
   const {error:pe}=await db.from("profiles").upsert({id:data.user.id,full_name:"",role:"customer"});
   if(pe){toast("تم إنشاء الحساب، لكن تعذر إنشاء الملف الشخصي: "+pe.message);return}
 }
 toast(data.session?"تم إنشاء الحساب وتسجيل الدخول.":"تم إنشاء الحساب. راجع بريدك لتأكيده ثم سجّل الدخول.");
 await updateAuth();
}
async function signIn(){
 if(!db)return;
 const {data,error}=await db.auth.signInWithPassword({email:$("email").value.trim(),password:$("password").value});
 if(error){toast(error.message);return}
 toast("تم تسجيل الدخول بنجاح.");await updateAuth();
}
async function loadOrders(){
 const u=await currentUser();if(!u)return;
 const {data,error}=await db.from("orders").select("id,description,status,created_at").eq("customer_id",u.id).order("created_at",{ascending:false}).limit(20);
 if(error){$("orders").innerHTML='<p class="muted">تعذر تحميل الطلبات.</p>';return}
 $("orders").innerHTML=(data||[]).map(o=>`<p><b>${escapeHtml(o.id.slice(0,8))}</b><br>${escapeHtml(o.description)}<br><small class="muted">${escapeHtml(o.status)}</small></p>`).join("")||'<p class="muted">لا توجد طلبات حتى الآن.</p>';
}
async function sendOrder(){
 const u=await currentUser();if(!u){toast("سجّل الدخول أولًا.");return}
 const n=$("shopName").value.trim(),d=$("details").value.trim(),a=$("address").value.trim();
 if(!n||!d||!a){toast("اكتب اسم المحل والتفاصيل والعنوان.");return}
 const {error}=await db.from("orders").insert({
  customer_id:u.id,order_type:"anything",description:`المحل: ${n}\nالتفاصيل: ${d}`,
  delivery_address:a,payment_method:"cash",payment_status:"pending",status:"pending"
 });
 if(error){toast("لم يتم حفظ الطلب: "+error.message);return}
 $("shopName").value=$("details").value=$("address").value="";
 toast("تم حفظ طلبك في قاعدة البيانات.");await loadOrders();
}
$("search").addEventListener("input",renderShops);
$("signup").onclick=signUp;$("login").onclick=signIn;$("send").onclick=sendOrder;
$("logout").onclick=async()=>{await db.auth.signOut();toast("تم تسجيل الخروج.");await updateAuth()};
renderCats();renderShops();
if(db){db.auth.onAuthStateChange(()=>{updateAuth()});loadShops();updateAuth()}
if("serviceWorker" in navigator)window.addEventListener("load",()=>navigator.serviceWorker.register("./sw.js").catch(()=>{}));
