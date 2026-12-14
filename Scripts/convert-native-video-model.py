#!/usr/bin/env python3
"""Rebuild the pinned FSRCNN x2 CoreML model; no application runtime dependency."""
from tensorboard.compat.proto import graph_pb2
from pathlib import Path
import numpy as np
import coremltools as ct
from coremltools.models.neural_network import NeuralNetworkBuilder, flexible_shape_utils
from coremltools.models import datatypes
root = Path(__file__).resolve().parents[1] / 'Vendor/KSPlayer/Models'
g=graph_pb2.GraphDef();g.ParseFromString((root/'FSRCNN_x2.pb').read_bytes())
const={}
for n in g.node:
 if n.op=='Const':
  t=n.attr['value'].tensor
  if t.dtype==1:
   a=np.frombuffer(t.tensor_content,dtype=np.float32).copy() if t.tensor_content else np.array(t.float_val,dtype=np.float32)
   shape=[d.size for d in t.tensor_shape.dim]
   const[n.name]=a.reshape(shape)
b=NeuralNetworkBuilder([('luma',datatypes.Array(1,90,160))],[('enhanced',datatypes.Array(1,180,320))],disable_rank5_shape_mapping=True)
prev='luma'
for i in range(1,9):
 w=const[f'f{i}'];h,width,ci,co=w.shape
 name=f'conv{i}'
 b.add_convolution(name,kernel_channels=ci,output_channels=co,height=h,width=width,stride_height=1,stride_width=1,border_mode='same',groups=1,W=w,b=const.get(f'b{i}') if i<8 else None,has_bias=i<8,input_name=prev,output_name=name)
 prev=name
 if i<8:
  b.add_activation(f'prelu{i}','PRELU',name,f'prelu{i}',params=const[f'alpha{i}']);prev=f'prelu{i}'
b.add_reorganize_data('shuffle',prev,'shuffle',mode='DEPTH_TO_SPACE',block_size=2)
b.add_scale('output',W=np.array([255.],dtype=np.float32),b=const['b8']*255,has_bias=True,input_name='shuffle',output_name='enhanced',shape_scale=[1],shape_bias=[1])
b.set_pre_processing_parameters(image_input_names=['luma'],image_scale=1/255)
spec=b.spec
spec.description.output[0].type.imageType.width=320;spec.description.output[0].type.imageType.height=180
spec.description.output[0].type.imageType.colorSpace=ct.proto.FeatureTypes_pb2.ImageFeatureType.GRAYSCALE
for name in ['luma','enhanced']:
 flexible_shape_utils.update_image_size_range(spec,name,size_range=flexible_shape_utils.NeuralNetworkImageSizeRange(height_range=(16,360) if name=='luma' else (32,720),width_range=(16,640) if name=='luma' else (32,1280)))
spec.description.metadata.shortDescription='FSRCNN x2 luminance super resolution; original Apache-2.0 pretrained weights by Saafke.'
spec.description.metadata.author='Saafke / Yingxia CoreML conversion'
spec.description.metadata.license='Apache-2.0'
ct.utils.save_spec(spec,str(root.parent/'Sources/KSPlayer/Resources/FSRCNNx2.mlmodel'))
