const f=new URLSearchParams(location.hash.slice(1)),$=i=>document.getElementById(i);
const was=history.state||{},reloaded=(performance.getEntriesByType("navigation")[0]||{}).type==="reload";
const main=f.has("on")?{on:f.get("on"),box:f.get("on")==="box",told:(f.get("notice")||"").split(","),connect:f.get("connect")||"",way:f.get("way")||""}:{on:was.on,box:was.box,told:reloaded&&was.told||[]};
if(main.box)$("here").hidden=true;
history.replaceState(main,"",location.pathname);
const notices={unanswered:"The CYFR at {CYFR} did not answer.",unleft:"The CYFR you left did not let go in time, so the app started again and opened nothing. Choose a CYFR on the left to open it.",unrouted:"The app could not open its way to the CYFR at {CYFR}, so it loaded nothing from it. Connect again."};
let me="",started=false,epoch=0,run=0,found=false,busy=false,checks=0;
const steps={terminal:"Linking cyfr as /usr/local/bin/cyfr, so cyfr up, cyfr down and the rest work in Terminal: macOS asks for your password",noterminal:"cyfr is not in Terminal. To link it, run there: sudo mkdir -p /usr/local/bin && sudo ln -s /Applications/CYFR.app/Contents/Resources/cyfr /usr/local/bin/cyfr",files:"Getting CYFR's files",settings:"Writing its settings",images:"Downloading CYFR",start:"Starting CYFR"};
// bad: the sentence says something failed or was refused; more, what
// follows it, each piece text or {code}, a command set as code.
// An @name in what the page says is kept on one line (.handle): none breaks
// at its hyphen.
function said(n,t){for(const [i,part] of (t||"").split(/(@[a-z0-9]+(?:-[a-z0-9]+)*)/).entries()){if(i%2){const h=document.createElement("span");h.className="handle";h.textContent=part;n.append(h)}else if(part)n.append(part)}}
function say(t,bad,more){const n=$("notice");n.textContent="";said(n,t);for(const m of more||[]){if(typeof m==="string")n.append(m);else{const c=document.createElement("code");c.textContent=m.code;n.append(c)}}n.className=bad?"bad":""}
function folder(a){if(a.folder){$("folder").textContent=a.folder;found=!!a.found;offer()}}
function offer(){$("go").hidden=$("wayin").hidden=busy||started||!found}
// What this computer lacks: Docker's answer, the AppArmor profile where it
// is not loaded, and the commands for both in one list. Set up and start is
// offered once nothing is lacking.
function checked(a){const d=a.docker||{},fix=d.commands||[],lacks=!d.ready||!!d.profile;$("docker").textContent=!a.docker?a.error:d.ready?"Docker answers on this computer.":d.sentence+".";
$("profile").textContent=d.profile?d.profile+".":"";$("profile").hidden=!d.profile;$("copiedrun").textContent="";$("commands").textContent=fix.join("\n");$("run").hidden=$("commands").hidden=!fix.length;if(d.page)$("page").href=d.page;$("install").hidden=!d.page;$("recheck").hidden=!lacks;$("start").hidden=lacks}
// The one check, under the notice told: why a setup failed, or none. Only
// the last one asked is drawn.
function check(told){say(told,!!told);$("docker").textContent="Checking whether Docker answers\u2026";$("progress").hidden=$("profile").hidden=$("run").hidden=$("commands").hidden=$("install").hidden=$("recheck").hidden=$("start").hidden=true;
const no=++checks;post("/bootstrap/docker",{}).then(a=>{if(no===checks)checked(a)})}
// A setup running or done is drawn. One that failed leaves its sentence, and
// the page is as at first: the check runs again, and what follows it is the
// check's.
function progress(p){run=p.run||0;busy=!p.done&&!p.error;if(p.done)found=true;$("choose").hidden=true;$("setup").hidden=false;$("back").hidden=busy||!!p.done;
if(p.error){started=false;offer();check(p.error+".");return}
$("progress").hidden=false;$("progress").textContent=["Setting up CYFR in "+p.folder].concat(p.steps.map(i=>steps[i]||i)).join("\n")+(busy?"\u2026":"");
$("recheck").hidden=$("start").hidden=true;offer();if(p.done)say("CYFR is set up in "+p.folder+" and started.");
if(busy)post("/bootstrap/setup",{seen:p.seq}).then(a=>a.setup?progress(a.setup):say(a.error,true));else if(started){started=false;if(p.steps.includes("noterminal"))offer();else opening()}}
function begin(){started=true;say("");post("/bootstrap/start",{run}).then(a=>{folder(a);if(a.setup)progress(a.setup);if(a.error)say(a.error,true)})}
function opening(){$("go").hidden=true;say("Opening CYFR\u2026");post("/bootstrap/open",{run}).then(a=>{if(a.next){if(main.box)location.replace(a.next);return}say(a.error||"CYFR did not open.",true);$("go").hidden=false})}
function ask(p,b){return fetch(p,{method:"POST",headers:{"Content-Type":"application/json"},body:JSON.stringify(Object.assign({epoch},b))})}
function answer(r){return r.ok?r.json():{error:"This page is not the app's own. Quit the app and open it again."}}
function stopped(){return{error:"The app's connection stopped. Quit it and open it again."}}
function post(p,b){return ask(p,b).then(answer,stopped)}
// The page's first request can reach main before main has heard that this
// document is the chooser, and then goes without the run token main adds;
// cyfr refuses it (403) having done nothing. So the first read of the state
// alone is asked again, for under two seconds in all, before the page says
// it is not the app's own.
function state(wait){return ask("/bootstrap/state",main.connect?{address:main.connect}:{}).then(r=>r.status===403&&wait<2000?new Promise(t=>setTimeout(t,wait)).then(()=>state(wait*2)):answer(r),stopped)}
// A CYFR reached by its link that has not let this computer in: its
// request, drawn here as a QR code from the modules cyfr answers with, its
// code in groups of four and its check. Three seconds after each answer
// while it shows, the same Connect is asked again (again), through the
// tunnel cyfr keeps for that request alone, until the CYFR lets this
// computer in or the person cancels, which cyfr is told (cancel): an ask
// the CYFR does not answer takes the link's ten seconds. Where cyfr could
// not reach the link's relay (offline), the page says so beside it.
// joinLast is the answer the request shows, timed and tried the asks
// (joinAt) whose TRYING began and ended, trying the timer of the one
// opening now.
let joinAt=null,joinNo=0,joinHome="",joinLast=null,timed=null,tried=null,trying=null;
// A QR code drawn from the modules cyfr answers with: a dark path on a
// light square of side size.
function qr(size,path,label){const n="http://www.w3.org/2000/svg",svg=document.createElementNS(n,"svg"),bg=document.createElementNS(n,"rect"),dark=document.createElementNS(n,"path");
svg.setAttribute("viewBox","0 0 "+size+" "+size);svg.setAttribute("shape-rendering","crispEdges");svg.setAttribute("role","img");svg.setAttribute("aria-label",label);
bg.setAttribute("width",size);bg.setAttribute("height",size);bg.setAttribute("fill","#fff");dark.setAttribute("d",path);dark.setAttribute("fill","#000");svg.append(bg,dark);return svg}
function draw(j){$("qr").replaceChildren(qr(j.size,j.path,"This computer's request as a QR code"))}
// A CYFR that let this computer in before and does not answer now is
// opening while the app tries it by itself: for TRYING the page says only
// that, asking again every three seconds as ever, since one waking or
// restarting is back within that. Then, or at once where that CYFR refused
// this computer itself, it does not open for you now, and the page names
// each case it cannot tell apart (the link's silence and a refusal say
// nothing of which) with its own next step: off or out of reach, it opens
// here once back; blocked or no longer in it, whoever runs it can say and
// invite you again; only this device taken off it, a device of yours still
// in there lets it in by its request, under it.
const WAITING="Waiting to be let in. The CYFR then opens here by itself.",PRESS="Once a device of yours allows it, press this CYFR in the list to open it.",TRYING=30000;
const NOOPEN=" does not open for you now",OUT="If you were blocked or are no longer in it, whoever runs it can tell you, and invite you again.",
SILENT="It may be off or out of reach: it then opens here by itself once it is back. "+OUT,REFUSED="It answered, and did not let this device in. "+OUT;
function joined(a){joinHome=a.cyfr;const b=!!a.join.before;$("letin").textContent=b?"The CYFR at":"Let this computer into the CYFR at";$("noopen").textContent=NOOPEN;$("silent").textContent=a.join.refused?REFUSED:SILENT;$("noopen").hidden=$("silent").hidden=$("onlythis").hidden=!b;$("invited").hidden=b;$("joining").textContent=a.cyfr;$("request").textContent=a.join.request;$("code").textContent=a.join.code.replace(/(.{4})(?=.)/g,"$1 ");$("check").textContent=a.join.check;$("relay").hidden=!a.join.offline;$("waiting").textContent=a.join.refused?PRESS:WAITING;draw(a.join);
// A CYFR that refused this computer itself is asked nothing more by the
// page: a press asks it again (desktop/link.go through.refused), which the
// page says where the waiting one says it opens by itself.
if(a.join.refused){joinNo++;return}
const at=joinAt,no=++joinNo;setTimeout(()=>{if(at===joinAt&&no===joinNo)post("/bootstrap/connect",Object.assign({again:true},at)).then(a=>{if(at===joinAt&&no===joinNo)connected(a)})},3000)}
// TRYING's end changes what is shown and nothing else: the ask queued or
// in flight goes on as it was, and an answer shows the moment it comes.
function untry(){clearTimeout(trying);trying=null}
function unjoin(){untry();joinAt=null;joinNo++;joinLast=null;$("copied").textContent=""}
// A CYFR open is main's to show, in the app; on a box's screen the page goes
// on to the device's pages, or, with something to tell, offers them.
function show(a,told){say(a.error||told,true,a.error&&a.again);const stay=!!(a.next&&told),join=!!(a.join&&joinAt),at=joinAt,
opening=join&&!main.box&&!!a.join.before&&!a.join.refused&&tried!==at;if(!join)unjoin();
if(!opening&&trying){untry();tried=at}
if(opening&&timed!==at){untry();timed=at;trying=setTimeout(()=>{trying=null;if(at===joinAt){tried=at;$("wait").hidden=true;$("join").hidden=false}},TRYING)}
if(opening&&!at.kept)$("which").textContent=a.cyfr;$("wait").hidden=!opening;$("join").hidden=!join||opening;if(join){joinLast=a;joined(a)}$("choose").hidden=stay||join;$("road").hidden=!stay;
if(stay){$("open").textContent=a.cyfr;$("words").onclick=()=>location.assign(a.next)}
else if(a.next&&main.box)location.replace(a.next)}
function connected(a){if(main.box||!a.next)show(a)}
// While a Connect the chooser made is in flight, its Connect form takes
// no press: the answer it waits for says what comes next.
function held(p){$("connecting").disabled=true;return p.finally(()=>{$("connecting").disabled=false})}
// A CYFR this computer keeps is opened, in the app with its name (called)
// alone on the page. One that does not answer now, as one restarting does
// not, is tried again by the app every three seconds until it opens; what it
// said stands meanwhile, and the rail is the way elsewhere.
let called="";
function opens(name){if(main.box)return;$("choose").hidden=true;$("wait").hidden=false;$("which").textContent=name}
function reopen(at,again){$("address").value=at;$("reopen").hidden=true;opens(called||at);if(!again)say(main.box?"Connecting\u2026":"");joinAt={address:at,kept:true};held(post("/bootstrap/connect",joinAt)).then(a=>{if(a.error&&a.retry&&!main.box){say(a.error+" The app keeps trying.",true);setTimeout(()=>reopen(at,true),3000);return}if(a.error){$("reopen").hidden=false;$("reopen").onclick=()=>reopen(at)}connected(a)})}
function box(){$("reopen").hidden=true;say("Opening This box\u2026");held(post("/bootstrap/box",{})).then(a=>{if(a.error){$("reopen").hidden=false;$("reopen").onclick=box}connected(a)})}
// A link's CYFR, or one an invitation at its address names (JOINS), is
// joined at its Connect, the person's own press, as the account signed in
// (me), which the page says while it works, on one line however long the
// name: until the answer, also where the press came before
// cyfr's first read named the account (pressed). Where a link was not whole,
// and only there, the page says where to find it again (again).
const JOINS=/^\s*(cyfr:|https?:\/\/[^\s\/?#]+\/invite#)/i;let pressed=null;
function saying(){say(me&&JOINS.test(pressed)?"Connecting as "+me+"\u2026":"Connecting\u2026");$("notice").className="one"}
function connect(address){$("reopen").hidden=true;pressed=address;saying();joinAt={address};held(post("/bootstrap/connect",joinAt)).then(a=>{pressed=null;connected(a.unread?{...a,again:again(address)}:a)})}
// Where to find a link again, by what its text says it is: a CYFR's own
// link, which a command prints again on the computer that runs it; an
// invitation, which only whoever sent it can send again; or, where the text
// names neither, both.
function again(address){const role=(address.trim().match(/^cyfr:\/\/link\/[^/#]+\/[^/#]+\/[^/#]+\/([a-z]+)/i)||[])[1],run=[" To see it again, run ",{code:"cyfr access link show"}," on the computer that runs that CYFR"];
return role==="invite"?[" To get a new one, ask whoever invited you."]:role==="setup"?[...run,"."]:[...run,"; for an invitation, ask whoever invited you."]}
// A setup done before this load is the run its presses carry, never drawn:
// whether its CYFR still runs is not known here, so the page shows the ways
// on, Set up and start (which sets up again) and Connect among them.
if(main.connect)opens("");
// A Connect pressed before this first read is answered: the read names the
// account it joins as, and neither shows nor opens anything else (pressed).
// The list's + (way=add) shows Connect, or the setup it is in the middle
// of, and goes on to no CYFR by itself, however soon it is pressed.
state(125).then(a=>{epoch=a.epoch||0;called=a.name||"";me=a.account||"";folder(a);if(a.setup)run=a.setup.run;if(pressed!==null){saying();return}const of=main.told.map(n=>n.split(" ")[1]).find(Boolean);if(main.way!=="add"&&(of||a.cyfr))$("address").value=of||a.cyfr;const told=main.told.map(n=>n.split(" ")).filter(([n])=>notices[n]).map(([n,of])=>notices[n].replace("{CYFR}",of||"")).join(" ");show(a,told);if(a.setup&&!a.setup.done)progress(a.setup);else if(main.connect)reopen(main.connect);else if(main.way==="box"&&main.box)box();else if(main.way!=="add"&&!told){if(a.resume)reopen(a.resume);else if(a.resume_box&&main.box)box()}});
$("connect").addEventListener("submit",e=>{e.preventDefault();connect($("address").value)});
// The address field holds one address, the CYFR shown filled in, and none
// where the list's + is pressed (way=add), to add another:
// a paste into it selects the whole field first, so the browser's own paste
// replaces what it holds wherever the caret was, and a field held while a
// Connect is in flight takes none. A filled field shown selected would not
// hold, since a click in it drops the selection.
$("address").addEventListener("paste",()=>$("address").select());
// What the page said of what the field held goes as the field changes, by a
// key or a picture's link: the notice, the line under it and Try again,
// which would act on the text before.
function cleared(){say("");told("");$("reopen").hidden=true}
$("address").addEventListener("input",cleared);
// The code reader: a picture of a CYFR's code dropped on the page, pasted
// or chosen, or the camera's frames, read here by jsQR, which this script
// carries (jsqr.js), so nothing is fetched to read one. What a code holds
// is as untrusted as a paste: text that is neither a CYFR link, cyfr: as
// cyfr tells one (desktop/link.go linkOf), nor an invitation at a CYFR's
// address (link.InvitationAt, which cyfr reads whole at Connect), is said
// to be no CYFR link and goes nowhere; either is put in the field as a
// paste puts it, for Connect to take by the one road, and is followed by
// nothing else. Only text is written.
// Bounds: a file over 20 MB is not opened; the engine decodes a picture
// off the page's thread and refuses one it cannot; a picture or a frame is
// read at 1600 pixels on its longer side at most, four frames a second;
// what a code holds is bounded by QR's own capacity, under 3 KB; a read
// that fails reads as no code. A
// connection in flight takes no code, as its field takes no paste. The
// camera is asked for video alone, and its stream stops once a link is
// read, the camera is closed, the page leaves Connect or is hidden, the
// camera goes, or the document goes; a picture's read that ends after the
// page moved on says nothing.
const NOLINK="That code is no CYFR link. A CYFR you are in opens by its address too: type it above.";
const LARGEST=20e6,SIDE=1600;let stream=null,watch=0;
function told(t,bad){const r=$("read");if(r){r.textContent=t||"";r.className=bad?"bad":""}}
function decoded(source,w,h){try{const s=Math.min(1,SIDE/Math.max(w,h)),c=document.createElement("canvas");c.width=Math.max(1,Math.round(w*s));c.height=Math.max(1,Math.round(h*s));
const g=c.getContext("2d",{willReadFrequently:true});g.drawImage(source,0,0,c.width,c.height);const r=jsQR(g.getImageData(0,0,c.width,c.height).data,c.width,c.height);return r?r.data:null}catch{return null}}
function took(text){if($("connecting").disabled)return false;if(!JOINS.test(text)){told(NOLINK,true);return false}
shut();$("address").value=text.trim();cleared();told("The link from the code is in the field above. Press Connect.");return true}
function picture(file){if(!file||$("connecting").disabled)return;if(file.size>LARGEST){told("That picture is over 20 MB. Use a smaller one.",true);return}told("Reading the picture\u2026");
createImageBitmap(file).then(b=>{const t=decoded(b,b.width,b.height);b.close();return t},()=>undefined).then(t=>{if($("connecting").disabled||!connectShown())told("");
else if(t===undefined)told("That file is not a picture the app can open.",true);else if(t==null)told("No code could be read in that picture. Use one with the whole code in it, in focus.",true);else took(t)})}
const connectShown=()=>!$("choose").hidden&&!document.hidden;
function camera(){if(stream){shut();told("");return}const no=++watch;$("camera").disabled=true;told("Starting the camera\u2026");
navigator.mediaDevices.getUserMedia({video:{width:{ideal:1280},height:{ideal:720}},audio:false}).then(s=>{$("camera").disabled=false;if(no!==watch||!connectShown()){s.getTracks().forEach(t=>t.stop());if(no===watch)told("");return}
stream=s;s.getTracks().forEach(t=>{t.onended=()=>{if(stream===s){shut();told("This computer has no camera.",true)}}});$("seen").srcObject=s;$("seen").hidden=false;$("camera").textContent="Close the camera";told("Hold the code up to the camera.");look(no)},
e=>{if(no!==watch)return;$("camera").disabled=false;const n=e&&e.name;told(n==="NotFoundError"?"This computer has no camera.":n==="NotAllowedError"?"The camera was refused. Allow the CYFR app to use it in this computer's settings, or drop a picture of the code.":"The camera did not start. Another app may be using it.",true)})}
function look(no){if(no!==watch)return;if(!connectShown()){shut();told("");return}const v=$("seen");if(v.videoWidth){const t=decoded(v,v.videoWidth,v.videoHeight);if(t!=null&&took(t))return}setTimeout(()=>look(no),250)}
function shut(){watch++;if(stream)stream.getTracks().forEach(t=>t.stop());stream=null;$("seen").srcObject=null;$("seen").hidden=true;$("camera").disabled=false;$("camera").textContent="Use the camera"}
// A box's screen offers no reader at all: it shows Connect before anyone
// has given a PIN, and a file chooser there would open the box's own files
// to whoever stands at it. Its box, its file input and its words are taken
// out of the page, so nothing opens the input by key or script, and none of
// its listeners is set: Connect there reads as the pasted link's alone. The
// camera is not offered where the engine has no way to one.
if(main.box)document.querySelectorAll("[data-reader]").forEach(e=>e.remove());else{
if(!navigator.mediaDevices){$("withcamera").hidden=true;$("browse").textContent="Choose a picture"}
$("camera").addEventListener("click",camera);
$("browse").addEventListener("click",()=>$("picture").click());
$("picture").addEventListener("change",()=>{picture($("picture").files[0]);$("picture").value=""});
// A paste that carries a picture and no text is read, wherever it lands on
// Connect; a file dropped anywhere on the page is read there, and never
// opened in its place.
document.addEventListener("paste",e=>{const d=e.clipboardData,f=d&&!d.getData("text/plain")&&[...(d.files||[])].find(x=>/^image\//.test(x.type));if(f&&!$("choose").hidden){e.preventDefault();picture(f)}});
const files=e=>!!e.dataTransfer&&[...e.dataTransfer.types].includes("Files");
document.addEventListener("dragover",e=>{if(files(e))e.preventDefault()});
document.addEventListener("drop",e=>{if(!files(e))return;e.preventDefault();if(!$("choose").hidden)picture(e.dataTransfer.files[0])});
document.addEventListener("visibilitychange",()=>{if(document.hidden&&stream){shut();told("")}});
addEventListener("pagehide",shut)}
function here(){$("choose").hidden=true;$("setup").hidden=false;check()}
$("here").addEventListener("click",here);
$("recheck").addEventListener("click",()=>check());
$("start").addEventListener("click",begin);
$("go").addEventListener("click",opening);
$("back").addEventListener("click",()=>{checks++;say("");$("setup").hidden=true;$("choose").hidden=false});
// What Copy did is said beside it, in sight wherever it was pressed.
function copy(from,to,failed){navigator.clipboard.writeText($(from).textContent).then(()=>{$(to).textContent="Copied."},()=>{$(to).textContent=failed})}
$("copy").addEventListener("click",()=>copy("request","copied","The request could not be copied: select it and copy it."));
$("copyrun").addEventListener("click",()=>copy("commands","copiedrun","The commands could not be copied: select them and copy them."));
// Cancel says what the page said: a CYFR that let this computer in before
// in the page's own one sentence, any other that this computer is not let in.
$("unjoin").addEventListener("click",()=>{const at=joinAt&&joinHome,before=!$("silent").hidden,said=joinLast&&joinLast.join.refused?REFUSED:SILENT;unjoin();show({});if(at)post("/bootstrap/cancel",{cyfr:at});
say(before?"The CYFR at "+at+NOOPEN+". "+said:"This computer is not let in. Its request stays the same: connect again to show it.")});
// Ways in: how the CYFR set up in the folder shown is reached, and a change
// of its browser address. The kinds, who reaches CYFR by each, the options
// each takes and every sentence are the engine's, as cyfr access says them.
// A change is shown first; cyfr keeps the one it showed under a number, and
// Make this change names that number and nothing else of it. An edit drops
// what was shown, and a preview answered after an edit is not shown. After
// a change whose outcome the app does not know, the page takes no input
// and offers only Back; Ways in reads the state afresh. The link for the
// CYFR app is shown as cyfr access link show prints it, with its QR code,
// or why there is none, as each look or change answers it: a change
// refused answers the link's on or off alone, so the page drops the link's
// text and code it showed and turns its switch by what is so now. The
// switch shows and makes the change of the link alone, on or off, as a
// change of the browser address is.
let ways={kinds:[]},radios=[],asking=0,shownNo=0,lost=false
function reach(){lost=$("taking").disabled=false;$("setup").hidden=true;$("reach").hidden=false;$("where").textContent=$("folder").textContent;unshown();say("Reading how CYFR is reached\u2026");post("/bootstrap/ways",{}).then(a=>{reached(a);say(a.error||(a.ways||{}).error,true)})}
function now(w){$("private").textContent=w.private;$("browser").textContent=w.browser||"None";$("kind").textContent=w.kind}
function linked(l){l=l||{};const shows=!!l.text;$("linkis").textContent=l.state||"Unknown";$("linkline").textContent=shows?l.line:"";$("linktext").textContent=shows?l.text:"";
$("linkline").hidden=$("linktext").hidden=$("linkqr").hidden=!shows;if(shows)$("linkqr").replaceChildren(qr(l.size,l.path,"The link as a QR code"));
$("linkwhy").textContent=l.why||"";$("linkwhy").hidden=!l.why;$("linkswitch").hidden=lost||!l.state;$("linkswitch").textContent=l.state==="on"?"Turn the link off":"Turn the link on"}
function reached(a){const w=a.ways||{};if(!w.kinds)return;ways=w;now(w);linked(w.link);radios=[];
$("kinds").replaceChildren(...w.kinds.map(k=>{const l=document.createElement("label"),r=document.createElement("input"),b=document.createElement("b"),who=document.createElement("span");
r.type="radio";r.name="kind";r.value=k.kind;r.checked=k.kind===w.kind;b.textContent=k.kind;who.textContent=k.who;l.append(r,b,who);radios.push(r);return l}));fields()}
function chosen(){const r=radios.find(r=>r.checked);return ways.kinds.find(k=>r&&k.kind===r.value)}
function field(o){return o.replace("-","")}
function fields(){const k=chosen()||{};for(const o of new Set(ways.kinds.flatMap(k=>k.options||[])))$("for"+field(o)).hidden=!(k.options||[]).includes(o);unshown()}
function unshown(){asking++;shownNo=0;$("shown").hidden=$("make").hidden=$("keep").hidden=true;$("show").hidden=false}
function preview(){const k=chosen();if(!k||lost)return;const way={kind:k.kind};for(const o of k.options||[])way[o.replace("-","_")]=$(field(o)).value.trim();previewOf(way)}
function previewOf(way){const mine=++asking;say("Working out the change\u2026");post("/bootstrap/preview",{way}).then(a=>{if(mine!==asking)return;const w=a.ways||{};if(w.private)now(w);say(a.error||w.error,true);if(!w.preview)return;
shownNo=a.shown||0;$("shown").textContent=w.preview.join("\n");$("shown").hidden=false;$("make").hidden=$("keep").hidden=!shownNo;$("show").hidden=!!shownNo})}
// A change setup's work answered with no reading of how CYFR is reached
// now is one whose outcome the app does not know: its sentence says what to
// do, and only Back is offered. One cyfr refused before asking anything
// offers the change shown again.
function make(){$("make").hidden=$("keep").hidden=$("leave").hidden=true;say("Making the change\u2026");
post("/bootstrap/change",{shown:shownNo}).then(a=>{const w=a.ways||{};reached(a);$("leave").hidden=false;$("shown").textContent=(w.said||[]).join("\n");$("shown").hidden=!w.said;
if(a.ways&&!w.kinds){lost=$("taking").disabled=true;$("show").hidden=$("linkswitch").hidden=true}else if(!w.kinds)unshown();say(a.error||w.error,true)})}
$("wayin").addEventListener("click",reach);
$("way").addEventListener("submit",e=>{e.preventDefault();preview()});
$("way").addEventListener("input",()=>{if(lost)return;fields();say("")});
$("make").addEventListener("click",make);
$("linkswitch").addEventListener("click",()=>{if(!lost)previewOf({link:(ways.link||{}).state==="on"?"off":"on"})});
$("keep").addEventListener("click",()=>{unshown();say("Nothing changed.")});
$("leave").addEventListener("click",()=>{$("reach").hidden=true;$("setup").hidden=false;say("")});
