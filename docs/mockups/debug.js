'use strict';

// Loaded exclusively by the developer preview. No real measurements are taken.
inspector.classList.remove('compact');
$('#inspector h2').textContent = 'Debug Statistics';
inspector.setAttribute('aria-label', 'Debug Statistics');
paths.gauge = 'M4 19a10 10 0 1 1 16 0ZM12 14l4.5-5M12 6v1M6 12h1m10 0h1M8 8l.7.7M13.5 14a1.5 1.5 0 1 1-3 0 1.5 1.5 0 1 1 3 0';
$('#inspector .summary').remove();
inspector.insertAdjacentHTML('beforeend', `
<div class="delay">
  <div class="subhead"><b>Client video delay</b><small>Last 30 s</small></div>
  <div class="metric"><strong id="median"></strong><span>ms</span><small>Median</small><span class="p95"><b id="p95"></b> ms p95</span></div>
  <svg id="plot" role="img" aria-label="Sample client video delay over 30 seconds, milliseconds" viewBox="0 0 300 113"></svg>
</div>
<div class="readings">
  <div>Presented<span data-stat="fps"></span></div>
  <div>Frame gap <small>p95</small><span>16.9 ms</span></div>
  <div>Frames dropped<span>0</span></div>
</div>
<div class="stages">
  <div class="subhead"><b>On this Mac</b><small>Median</small></div>
  <div id="breakdown"></div>
</div>
<div class="network">
  <div class="subhead"><b>Network</b><small>Estimated</small></div>
  <div>Round trip <small>RTT</small><span data-stat="rtt"></span></div>
  <div>RTT deviation<span data-stat="deviation"></span></div>
</div>
<button class="primary" data-act="benchmark">${icon('gauge')}Run Benchmark</button>
`);

// A fixed, illustrative series. Derive the headline values from the plotted samples.
function drawChart() {
  const samples = [11,11.7,11.2,12.3,12,12.7,11.7,12.5,13.4,14.1,13.2,11.9,12.2,11.1,12.7,16.4,17.3,13.9,12.3,12.1,11.3,11.8,13.8,12.4,11.7,12.3,12.8,11.4,10.9,12.4,11.8,12.8,13.4,13,14.7,18.2,15,14.3,12.4,12.9,12.3,12.1,11.7,12.7,11.1,11.3,10.6,11.9,12.3,12.8,11.6,13.2,14.5,13.6,12.8,13.4,12.7,12,12.4,12.2,12.8];
  const sorted = samples.slice().sort((a,b)=>a-b);
  const mid = sorted[Math.floor(sorted.length/2)];
  $('#median').textContent=mid.toFixed(1);
  $('#p95').textContent=sorted[Math.ceil(sorted.length*.95)-1].toFixed(1);
  const points = samples.map((y,i)=>[24+i*4.5,87-(y-8)*6.5]);
  const trace = 'M'+points.join(' L');
  $('#plot').innerHTML=`<defs><linearGradient id="fade" x2="0" y2="1"><stop stop-color="#0a84ff" stop-opacity=".34"/><stop offset="1" stop-color="#0a84ff" stop-opacity=".025"/></linearGradient></defs>
    ${[20,16,12,8].map((v,i)=>`<path d="M24 ${9+i*26}h270" stroke="#536073" stroke-opacity=".19" stroke-width=".7" stroke-dasharray="${i===3?'0':'3 3'}"/><text x="0" y="${13+i*26}">${v}</text>`).join('')}
    <path d="${trace} V87H24Z" fill="url(#fade)"/>
    <path d="${trace}" fill="none" stroke="#087bf3" stroke-width="2" stroke-linejoin="round"/>
    <circle cx="294" cy="${points[60][1]}" r="3.7" fill="#087bf3" stroke="white" stroke-width="1.4"/>
    <text x="24" y="106">−30 s</text><text x="159" y="106" text-anchor="middle">−15 s</text><text x="294" y="106" text-anchor="end">Now</text>`;
  const stages = [['Decode queue',.7],['Decode',3.1],['Render queue',1.4],['Presentation',7.2]];
  $('#breakdown').innerHTML=stages.map(([label,ms])=>`<div><label>${label}</label><i style="--portion:${ms/8*100}%"></i><span>${ms.toFixed(1)} ms</span></div>`).join('');
}
drawChart();

action('benchmark').onclick = () => {
  sheet('Run Benchmark',
    '<p>Preview a 30-second warm-up and two-minute Daylight run. The sample finishes instantly.</p><p>H.264 · 1920 × 1080 · 60 fps</p>',
    'Preview Result', () => {
      sheet('Sample result',
        '<p>60 fps presented · 0 dropped frames</p><p>Client video delay<br>12.4 ms median · 15.0 ms p95</p><small>Illustrative data only. No benchmark ran.</small>');
    });
};
