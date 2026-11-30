/** Arcade motion estimator; not a measure of real-world velocity. */
export const clamp=(n,min,max)=>Math.min(max,Math.max(min,n));
export const round=(n,d=2)=>Number(n.toFixed(d));
export const magnitude=v=>v&&[v.x,v.y,v.z].every(Number.isFinite)?Math.hypot(v.x,v.y,v.z):0;
export const angleDifference=(value,base)=>((value-base+540)%360)-180;
export const normalizedAim=(gamma,centerGamma)=>{
  if(!Number.isFinite(gamma)||!Number.isFinite(centerGamma)) return 0;
  return round(clamp(angleDifference(gamma,centerGamma)/70,-1,1),3);
};
export function estimateThrow(samples,releasedAt,gamma,centerGamma){
  const recent=samples.filter(s=>Number.isFinite(s.t)&&s.t<=releasedAt&&releasedAt-s.t<=750);
  let weightedPeak=0,rawPeak=0,weightedSum=0,weightSum=0,twist=0,twistWeight=0;
  for(const s of recent){
    const age=releasedAt-s.t,weight=Math.exp(-age/220),accel=clamp(magnitude(s.accel),0,80);
    rawPeak=Math.max(rawPeak,accel);
    weightedPeak=Math.max(weightedPeak,accel*weight);
    weightedSum+=accel*weight;
    weightSum+=weight;
    if(age<=280){
      // Use a measured rate where present, else short-term orientation change.
      // This is an arcade estimate rather than measured ball spin.
      const alpha=s.rotation?.alpha, gammaRate=s.rotation?.gamma;
      const rate=Number.isFinite(alpha)&&Math.abs(alpha)>1?alpha:
        Number.isFinite(gammaRate)&&Math.abs(gammaRate)>1?gammaRate:s.orientationRate;
      if(Number.isFinite(rate)){
        twist+=clamp(rate,-360,360)*weight;
        twistWeight+=weight;
      }
    }
  }
  const weightedMean=weightSum?weightedSum/weightSum:0;
  const power=recent.length?clamp(((weightedPeak-0.8)/13.5)*0.85+(weightedMean/13)*0.15,0.025,1):0.025;
  const spin=twistWeight?clamp((twist/twistWeight)/200,-1,1):0;
  return {power:round(power,3),aim:normalizedAim(gamma,centerGamma),spin:round(spin,3),
   features:{rawPeakAcceleration:round(rawPeak),weightedPeakAcceleration:round(weightedPeak),
   weightedMeanAcceleration:round(weightedMean),sampleCount:recent.length}};
}
