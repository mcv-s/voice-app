"""Specialize the pinned Apache-2.0 masked Granite Core ML graph for 15 s windows.
Run with coremltools 9.0's protobuf definitions. No trained weights are bundled.
"""
import hashlib
from pathlib import Path
import sys
import urllib.request
from coremltools.proto import Model_pb2

url = ("https://huggingface.co/swaynehales/granite-speech-5.0-470m-turboctc-coreml-masked-8bit/"
       "resolve/c16890d4b8f692cb9b204e6c425e1e6b10d311d2/GraniteSpeech.mlpackage/Data/com.apple.CoreML/model.mlmodel")
data = Path(sys.argv[1]).read_bytes() if len(sys.argv) > 1 else urllib.request.urlopen(url, timeout=60).read()
assert hashlib.sha256(data).hexdigest() == '6f5de012b1ea44d45a6f3dd4055be4697cffbd21441f0b39eb09d7d7856d1745'
model = Model_pb2.Model.FromString(data)
main = model.mlProgram.functions["main"]
block = main.block_specializations["CoreML8"]
assert len(block.operations) == 2133

def resize(dims):
    # Reduce time by 16, retaining channels, vocabulary, heads and 128-frame attention blocks.
    if len(dims) == 5:
        axis = 1 if dims[0] == 1 else 2
    elif len(dims) == 3 and dims[1] == 2048:
        axis = 2  # channel-first convolution, including three samples of padding per side
    elif len(dims) in (2, 3, 4) and dims[1] != 1:
        axis = 1
    else:
        return
    value = dims[axis]
    padding = 6 if value in (16390, 8198, 4102) else 0
    assert (value - padding) % 16 == 0
    dims[axis] = (value - padding) // 16 + padding

def resize_tensor(t):
    dims = [d.constant.size for d in t.tensorType.dimensions]
    resize(dims)
    for dim, value in zip(t.tensorType.dimensions, dims):
        dim.constant.size = value

shapes = {op.inputs["shape"].arguments[0].name for op in block.operations if op.type == "reshape"}
for op in block.operations:
    if op.type == "const":
        name = op.outputs[0].name
        value = op.attributes["val"]
        if name in shapes:
            resize(value.immediateValue.tensor.ints.values)
        elif name in ("positions_1", "positions_3", "positions"):
            # Replace range constants instead of reading a shorter tensor from the old blob.
            resize_tensor(value.type)
            resize_tensor(op.outputs[0].type)
            count = value.type.tensorType.dimensions[1].constant.size
            value.ClearField("blobFileValue")
            value.immediateValue.tensor.ints.values.extend(range(count))
    elif op.type != "constexpr_lut_to_dense":
        for out in op.outputs:
            resize_tensor(out.type)
resize_tensor(main.inputs[0].type)
resize(model.description.input[0].type.multiArrayType.shape)
resize(model.description.output[0].type.multiArrayType.shape)
meta = model.description.metadata.userDefined
meta["feature_frames"] = "1024"
meta["audio_seconds"] = "20.48"
meta["modification_notice"] += ". iScribr shortened time axes and position constants to 1024 frames."
assert list(model.description.input[0].type.multiArrayType.shape) == [1, 1024, 320]
assert list(model.description.output[0].type.multiArrayType.shape) == [1, 256]
target = Path(__file__).resolve().parents[1] / "iScribr/GraniteEncoder.graph"
target.write_bytes(model.SerializeToString(deterministic=True))
print(target, hashlib.sha256(target.read_bytes()).hexdigest())
