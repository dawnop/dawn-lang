cuda_tile.module @m {
  entry @fused_rmsnorm_bf16_large(%arg0: tile<ptr<bf16>>, %arg1: tile<ptr<bf16>>, %arg2: tile<ptr<f32>>, %arg3: tile<f32>, %arg4: tile<ptr<bf16>>) {
    %0 = make_token : token
    %1 = constant <i32: 0> : tile<i32>
    %2 = constant <i32: 3> : tile<i32>
    %3 = constant <i32: 1> : tile<i32>
    %4 = constant <f32: 0.0> : tile<f32>
    %5 = for %6 in (%1 to %2, step %3) : tile<i32> iter_values(%7 = %4) -> (tile<f32>) {
      %8 = assume div_by<16>, %arg0 : tile<ptr<bf16>>
      %9 = make_tensor_view %8, shape = [8, 3072], strides = [3072, 1] : tensor_view<8x3072xbf16, strides=[3072, 1]>
      %10 = make_partition_view %9 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<8x3072xbf16, strides=[3072, 1]>, dim_map=[0, 1]>
      %11, %12, %13 = get_tile_block_id : tile<i32>
      %14, %15 = load_view_tko weak %10[%11, %6] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<8x3072xbf16, strides=[3072, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xbf16>, token
      %16 = assume div_by<16>, %arg1 : tile<ptr<bf16>>
      %17 = make_tensor_view %16, shape = [8, 3072], strides = [3072, 1] : tensor_view<8x3072xbf16, strides=[3072, 1]>
      %18 = make_partition_view %17 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<8x3072xbf16, strides=[3072, 1]>, dim_map=[0, 1]>
      %19, %20 = load_view_tko weak %18[%11, %6] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<8x3072xbf16, strides=[3072, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xbf16>, token
      %21 = ftof %14 rounding<nearest_even> : tile<1x1024xbf16> -> tile<1x1024xf32>
      %22 = ftof %19 rounding<nearest_even> : tile<1x1024xbf16> -> tile<1x1024xf32>
      %23 = addf %21, %22 rounding<nearest_even> : tile<1x1024xf32>
      %24 = mulf %23, %23 rounding<nearest_even> : tile<1x1024xf32>
      %25 = reshape %24 : tile<1x1024xf32> -> tile<1024xf32>
      %26 = reduce %25 dim=0 identities=[0.0 : f32] : tile<1024xf32> -> tile<f32> (%27: tile<f32>, %28: tile<f32>) {
        %29 = addf %27, %28 rounding<nearest_even> : tile<f32>
        yield %29 : tile<f32>
      }
      %30 = addf %7, %26 rounding<nearest_even> : tile<f32>
      continue %30 : tile<f32>
    }
    %31 = constant <f32: 3072.0> : tile<f32>
    %32 = divf %5, %31 rounding<nearest_even> : tile<f32>
    %33 = addf %32, %arg3 rounding<nearest_even> : tile<f32>
    %34 = sqrt %33 rounding<nearest_even> : tile<f32>
    %35 = constant <i32: 0> : tile<i32>
    %36 = constant <i32: 0> : tile<i32>
    %37 = assume div_by<16>, %arg0 : tile<ptr<bf16>>
    %38 = make_tensor_view %37, shape = [8, 3072], strides = [3072, 1] : tensor_view<8x3072xbf16, strides=[3072, 1]>
    %39 = make_partition_view %38 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<8x3072xbf16, strides=[3072, 1]>, dim_map=[0, 1]>
    %40, %41, %42 = get_tile_block_id : tile<i32>
    %43, %44 = load_view_tko weak %39[%40, %36] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<8x3072xbf16, strides=[3072, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xbf16>, token
    %45 = assume div_by<16>, %arg1 : tile<ptr<bf16>>
    %46 = make_tensor_view %45, shape = [8, 3072], strides = [3072, 1] : tensor_view<8x3072xbf16, strides=[3072, 1]>
    %47 = make_partition_view %46 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<8x3072xbf16, strides=[3072, 1]>, dim_map=[0, 1]>
    %48, %49 = load_view_tko weak %47[%40, %36] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<8x3072xbf16, strides=[3072, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xbf16>, token
    %50 = ftof %43 rounding<nearest_even> : tile<1x1024xbf16> -> tile<1x1024xf32>
    %51 = ftof %48 rounding<nearest_even> : tile<1x1024xbf16> -> tile<1x1024xf32>
    %52 = addf %50, %51 rounding<nearest_even> : tile<1x1024xf32>
    %53 = assume div_by<16>, %arg2 : tile<ptr<f32>>
    %54 = make_tensor_view %53, shape = [1, 3072], strides = [3072, 1] : tensor_view<1x3072xf32, strides=[3072, 1]>
    %55 = make_partition_view %54 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x3072xf32, strides=[3072, 1]>, dim_map=[0, 1]>
    %56, %57 = load_view_tko weak %55[%35, %36] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x3072xf32, strides=[3072, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %58 = reshape %34 : tile<f32> -> tile<1x1xf32>
    %59 = broadcast %58 : tile<1x1xf32> -> tile<1x1024xf32>
    %60 = divf %52, %59 rounding<nearest_even> : tile<1x1024xf32>
    %61 = mulf %60, %56 rounding<nearest_even> : tile<1x1024xf32>
    %62 = ftof %61 rounding<nearest_even> : tile<1x1024xf32> -> tile<1x1024xbf16>
    %63 = assume div_by<16>, %arg4 : tile<ptr<bf16>>
    %64 = make_tensor_view %63, shape = [8, 3072], strides = [3072, 1] : tensor_view<8x3072xbf16, strides=[3072, 1]>
    %65 = make_partition_view %64 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<8x3072xbf16, strides=[3072, 1]>, dim_map=[0, 1]>
    %66, %67, %68 = get_tile_block_id : tile<i32>
    %69 = constant <i32: 4> : tile<i32>
    %70 = muli %67, %69 : tile<i32>
    %71 = store_view_tko weak %62, %65[%40, %70] token=%0 : tile<1x1024xbf16>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<8x3072xbf16, strides=[3072, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    %72 = constant <i32: 1> : tile<i32>
    %73, %74 = load_view_tko weak %39[%40, %72] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<8x3072xbf16, strides=[3072, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xbf16>, token
    %75, %76 = load_view_tko weak %47[%40, %72] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<8x3072xbf16, strides=[3072, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xbf16>, token
    %77 = ftof %73 rounding<nearest_even> : tile<1x1024xbf16> -> tile<1x1024xf32>
    %78 = ftof %75 rounding<nearest_even> : tile<1x1024xbf16> -> tile<1x1024xf32>
    %79 = addf %77, %78 rounding<nearest_even> : tile<1x1024xf32>
    %80, %81 = load_view_tko weak %55[%35, %72] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x3072xf32, strides=[3072, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %82 = divf %79, %59 rounding<nearest_even> : tile<1x1024xf32>
    %83 = mulf %82, %80 rounding<nearest_even> : tile<1x1024xf32>
    %84 = ftof %83 rounding<nearest_even> : tile<1x1024xf32> -> tile<1x1024xbf16>
    %85 = constant <i32: 4> : tile<i32>
    %86 = muli %67, %85 : tile<i32>
    %87 = constant <i32: 1> : tile<i32>
    %88 = addi %86, %87 : tile<i32>
    %89 = store_view_tko weak %84, %65[%40, %88] token=%71 : tile<1x1024xbf16>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<8x3072xbf16, strides=[3072, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    %90 = constant <i32: 2> : tile<i32>
    %91, %92 = load_view_tko weak %39[%40, %90] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<8x3072xbf16, strides=[3072, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xbf16>, token
    %93, %94 = load_view_tko weak %47[%40, %90] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<8x3072xbf16, strides=[3072, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xbf16>, token
    %95 = ftof %91 rounding<nearest_even> : tile<1x1024xbf16> -> tile<1x1024xf32>
    %96 = ftof %93 rounding<nearest_even> : tile<1x1024xbf16> -> tile<1x1024xf32>
    %97 = addf %95, %96 rounding<nearest_even> : tile<1x1024xf32>
    %98, %99 = load_view_tko weak %55[%35, %90] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x3072xf32, strides=[3072, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %100 = divf %97, %59 rounding<nearest_even> : tile<1x1024xf32>
    %101 = mulf %100, %98 rounding<nearest_even> : tile<1x1024xf32>
    %102 = ftof %101 rounding<nearest_even> : tile<1x1024xf32> -> tile<1x1024xbf16>
    %103 = constant <i32: 4> : tile<i32>
    %104 = muli %67, %103 : tile<i32>
    %105 = constant <i32: 2> : tile<i32>
    %106 = addi %104, %105 : tile<i32>
    %107 = store_view_tko weak %102, %65[%40, %106] token=%89 : tile<1x1024xbf16>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<8x3072xbf16, strides=[3072, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    return
  }
}
