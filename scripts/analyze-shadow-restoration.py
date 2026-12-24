#!/usr/bin/env python3
"""Replay metrics for ShadowSceneComparisonTests; requires numpy and Pillow.
No clean reference exists for the captured video: weak-step reduction is a
proxy, not a claim that all removed gradients were compression artifacts.
"""
import argparse,json
from pathlib import Path
import numpy as np
from PIL import Image,ImageDraw
p=argparse.ArgumentParser();p.add_argument('directory',type=Path);args=p.parse_args()
root=args.directory; W,H=1920,1200

def read(name):
 a=np.fromfile(root/(name+'.p010'),dtype='<u2').astype(np.float32)/256
 if a.size != W*H*3//2: raise ValueError('Expected 1920x1200 P010')
 return a[:W*H].reshape(H,W),a[W*H:].reshape(H//2,W//2,2)
def preview(name):
 y,uv=read(name); y=(y-16)/219; uv=(uv.repeat(2,0).repeat(2,1)-128)/224
 rgb=np.stack([y+1.5748*uv[:,:,1],y-.187324*uv[:,:,0]-.468124*uv[:,:,1],y+1.8556*uv[:,:,0]],2)
 im=Image.fromarray(np.uint8(np.clip(rgb,0,1)*255+.5));im.save(root/(name+'.png'));return im
source,suv=read('source');bright=source>=96
uvbright=bright.reshape(H//2,2,W//2,2).any(axis=(1,3))
rois={'ceiling':[500,80,1200,260],'floor':[450,800,1150,1020]}
report={'size':[W,H],'units':'8-bit-equivalent limited-range Y codes; raw P010 comparison',
        'limitations':['No clean reference: step and edge metrics are proxies, not perceptual ground truth.',
                      'Timing covers synchronous GPU restoration only, not end-to-end display latency.',
                      'PNG previews are 8-bit; raw metrics retain 10-bit precision.'], 'amounts':{}}
preview('source')
for amount in [a for a in [30,64,100] if (root/f"new-{a}.p010").exists()]:
 old,ouv=read('old-'+str(amount));new,nuv=read('new-'+str(amount))
 result={'brightYChangedPixels':int(np.count_nonzero(new[bright]!=source[bright])),
         'brightYTotalPixels':int(bright.sum()),
         'sharedBrightUVChangedComponents':int(np.count_nonzero(nuv[uvbright]!=suv[uvbright])),
         'p010LowSixBitsNonzero':int(np.count_nonzero(np.fromfile(root/f'new-{amount}.p010',dtype='<u2')&63)),
         'weakSteps':{}}
 for name,(x0,y0,x1,y1) in rois.items():
  a=source[y0:y1,x0:x1]; b=old[y0:y1,x0:x1]; c=new[y0:y1,x0:x1]
  oldvalues=[];newvalues=[]
  for axis in [0,1]:
   t=np.moveaxis(a,axis,-1); o=np.moveaxis(b,axis,-1);n=np.moveaxis(c,axis,-1)
   step=np.abs(t[...,2:-1]-t[...,1:-2])
   flat=(np.abs(t[...,1:-2]-t[...,:-3])<=.25)&(np.abs(t[...,3:]-t[...,2:-1])<=.25)
   mask=flat&(step>=.5)&(step<=3)&(t[...,1:-2]>16)&(t[...,2:-1]<64)
   oldvalues.extend(np.abs(o[...,2:-1]-o[...,1:-2])[mask]);newvalues.extend(np.abs(n[...,2:-1]-n[...,1:-2])[mask])
  bo=np.array(oldvalues);bn=np.array(newvalues)
  result['weakSteps'][name]={'roi':[x0,y0,x1,y1],'sampleCount':len(bo),'oldMeanJump':float(bo.mean()),'newMeanJump':float(bn.mean()),'reductionPercent':float((1-bn.mean()/bo.mean())*100),
                           'oldMeanLuma':float(b.mean()),'newMeanLuma':float(c.mean())}
 # Source-defined strong detail samples within the two windows + fridge.
 x0,y0,x1,y1=880,380,1540,720
 a=source[y0:y1,x0:x1];b=old[y0:y1,x0:x1];c=new[y0:y1,x0:x1]
 preserved=[];before=[];weakBefore=[];weakAfter=[]
 for axis in [0,1]:
  ds=np.abs(np.diff(a,axis=axis));db=np.abs(np.diff(b,axis=axis));dc=np.abs(np.diff(c,axis=axis))
  valid=(ds>=4)&(db>=1)
  before.extend(db[valid]);preserved.extend(dc[valid])
  weak=(ds>=.5)&(ds<4)&(db>=.25)
  weakBefore.extend(db[weak]);weakAfter.extend(dc[weak])
 result['detailEdges']={'roi':[x0,y0,x1,y1],'sourceMinimumJump':4,'sampleCount':len(before),'meanContrastRetentionPercent':float(np.mean(preserved)/np.mean(before)*100)}
 result['weakDetailEdges']={'roi':[x0,y0,x1,y1],'sourceJumpRange':[.5,4],'sampleCount':len(weakBefore),'meanContrastRetentionPercent':float(np.mean(weakAfter)/np.mean(weakBefore)*100),'note':'Includes ambiguous low-contrast texture and artifacts; no clean reference available.'}
 report['amounts'][str(amount)]=result
 oldim=preview(f'old-{amount}');newim=preview(f'new-{amount}')
 # Large, explicitly labelled identical crops. No contrast enhancement.
 out=Image.new('RGB',(1400,550),'#202020');draw=ImageDraw.Draw(out)
 for col,(label,im) in enumerate([('BEFORE',oldim),('AFTER',newim)]):
  draw.text((col*700+12,10),f'{label} - Shadow Lift {amount}%',fill='white')
  out.paste(im.crop((500,80,1200,260)),(col*700,35))
  draw.text((col*700+12,225),'Window / fridge detail (same scale)',fill='white')
  out.paste(im.crop((880,380,1540,660)),(col*700,250))
 out.save(root/f'comparison-{amount}.png')
report['timings']=json.loads((root/'timings.json').read_text())
(root/'analysis.json').write_text(json.dumps(report,indent=2)+'\n')
print(json.dumps(report,indent=2))
