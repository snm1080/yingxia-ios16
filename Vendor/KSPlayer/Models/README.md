# FSRCNN ×2

The iOS 16 native video enhancement backend uses the pretrained FSRCNN ×2
network from Saafke/FSRCNN_Tensorflow, licensed under Apache-2.0. The original
license is retained as `FSRCNN-LICENSE`. It is a luminance super-resolution
network with learned convolution and PReLU parameters followed by subpixel
rearrangement. RGB chroma is preserved separately. This is not a bicubic or
Lanczos scaler presented as machine learning.

Pinned source revision: `6a4812c4ef1c4f5947d79beafa32a05a6eb4a94d`.

- Source: https://github.com/Saafke/FSRCNN_Tensorflow/blob/6a4812c4ef1c4f5947d79beafa32a05a6eb4a94d/models/FSRCNN_x2.pb
- Original weights `FSRCNN_x2.pb` SHA-256: `366b33f0084c7b3f2bf6724f0a2c77bca94fcec9d7b6d72389d330073b380d5c`.
- Converted resource `Sources/KSPlayer/Resources/FSRCNNx2.mlmodel`, 35,114 bytes,
  SHA-256: `0016f9a1cd3235b961d54b1dc078dbf43a90290803e3d85c5dea74ac3f0c2390`.

Conversion preserves all learned float32 parameters and layer order, uses a
grayscale image input normalized by 255, and converts the normalized output
back to grayscale pixels. The Core ML neural-network model supports iOS 16.2;
no TensorFlow or Python runtime is used for inference. Input shape ranges are
16–640 pixels wide and 16–360 high. Output is exactly twice the source size.

`Scripts/convert-native-video-model.py` rebuilds the resource with coremltools
8.1, numpy, and tensorboard 2.18.0 (development tools only). Package compilation
uses Xcode's coremlcompiler. Runtime work is serialized and subject to the
same thermal, low-power, HDR and processing-time limits as motion interpolation.
The default is off. Higher-resolution sources and content already filling
the output pixel size use the original picture. Model quality and real-time
throughput vary with content and device; this is not a 4K real-time claim.
