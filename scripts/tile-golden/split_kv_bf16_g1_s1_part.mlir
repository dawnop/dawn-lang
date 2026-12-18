cuda_tile.module @m {
  entry @split_kv_bf16_g1_s1_part(%arg0: tile<ptr<bf16>>, %arg1: tile<ptr<bf16>>, %arg2: tile<ptr<bf16>>, %arg3: tile<ptr<f32>>, %arg4: tile<ptr<f32>>, %arg5: tile<i32>) {
    %0 = make_token : token
    %1 = assume div_by<16>, %arg0 : tile<ptr<bf16>>
    %2 = make_tensor_view %1, shape = [8, 1, 64], strides = [64, 64, 1] : tensor_view<8x1x64xbf16, strides=[64, 64, 1]>
    %3 = make_partition_view %2 : partition_view<tile=(1x16x64), padding_value = zero, tensor_view<8x1x64xbf16, strides=[64, 64, 1]>, dim_map=[0, 1, 2]>
    %4, %5, %6 = get_tile_block_id : tile<i32>
    %7, %8, %9 = get_tile_block_id : tile<i32>
    %10, %11, %12 = get_tile_block_id : tile<i32>
    %13, %14 = load_view_tko weak %3[%6, %7, %11] token=%0 : partition_view<tile=(1x16x64), padding_value = zero, tensor_view<8x1x64xbf16, strides=[64, 64, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> tile<1x16x64xbf16>, token
    %15 = reshape %13 : tile<1x16x64xbf16> -> tile<16x64xbf16>
    %16 = assume div_by<16>, %arg1 : tile<ptr<bf16>>
    %17 = make_tensor_view %16, shape = [8, %arg5, 64], strides = [8384, 64, 1] : tile<i32> -> tensor_view<8x?x64xbf16, strides=[8384, 64, 1]>
    %18 = make_partition_view %17 : partition_view<tile=(1x64x64), padding_value = zero, tensor_view<8x?x64xbf16, strides=[8384, 64, 1]>, dim_map=[0, 1, 2]>
    %19 = assume div_by<16>, %arg2 : tile<ptr<bf16>>
    %20 = make_tensor_view %19, shape = [8, %arg5, 64], strides = [8384, 64, 1] : tile<i32> -> tensor_view<8x?x64xbf16, strides=[8384, 64, 1]>
    %21 = make_partition_view %20 : partition_view<tile=(1x64x64), padding_value = zero, tensor_view<8x?x64xbf16, strides=[8384, 64, 1]>, dim_map=[0, 1, 2]>
    %22, %23, %24 = get_index_space_shape %18 : partition_view<tile=(1x64x64), padding_value = zero, tensor_view<8x?x64xbf16, strides=[8384, 64, 1]>, dim_map=[0, 1, 2]> -> tile<i32>
    %25 = constant <i32: 0> : tile<i32>
    %26 = addi %23, %25 : tile<i32>
    %27 = constant <i32: 1> : tile<i32>
    %28 = divi %26, %27 signed : tile<i32>
    %29, %30, %31 = get_tile_block_id : tile<i32>
    %32 = constant <i32: 1> : tile<i32>
    %33 = remi %31, %32 signed : tile<i32>
    %34 = muli %33, %28 : tile<i32>
    %35 = mini %34, %23 signed : tile<i32>
    %36 = addi %35, %28 : tile<i32>
    %37 = mini %36, %23 signed : tile<i32>
    %38 = constant <i32: 1> : tile<i32>
    %39 = subi %arg5, %38 : tile<i32>
    %40 = constant <f32: -Infinity> : tile<16x1xf32>
    %41 = constant <f32: 0.0> : tile<16x1xf32>
    %42 = constant <f32: 0.0> : tile<16x64xf32>
    %43 = constant <i32: 1> : tile<i32>
    %44, %45, %46 = for %47 in (%35 to %37, step %43) : tile<i32> iter_values(%48 = %40, %49 = %41, %50 = %42) -> (tile<16x1xf32>, tile<16x1xf32>, tile<16x64xf32>) {
      %51, %52 = load_view_tko weak %18[%6, %47, %11] token=%0 : partition_view<tile=(1x64x64), padding_value = zero, tensor_view<8x?x64xbf16, strides=[8384, 64, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> tile<1x64x64xbf16>, token
      %53 = reshape %51 : tile<1x64x64xbf16> -> tile<64x64xbf16>
      %54 = permute %53 [1, 0] : tile<64x64xbf16> -> tile<64x64xbf16>
      %55 = constant <f32: 0.0> : tile<16x64xf32>
      %56 = mmaf %15, %54, %55 : tile<16x64xbf16>, tile<64x64xbf16>, tile<16x64xf32>
      %57 = constant <f32: 0.1803368777036667> : tile<16x64xf32>
      %58 = mulf %56, %57 rounding<nearest_even> : tile<16x64xf32>
      %59 = constant <i32: 64> : tile<i32>
      %60 = muli %47, %59 : tile<i32>
      %61 = reshape %60 : tile<i32> -> tile<1x1xi32>
      %62 = broadcast %61 : tile<1x1xi32> -> tile<16x64xi32>
      %63 = iota : tile<16xi32>
      %64 = reshape %63 : tile<16xi32> -> tile<16x1xi32>
      %65 = broadcast %64 : tile<16x1xi32> -> tile<16x64xi32>
      %66 = constant <i32: 0> : tile<16x64xi32>
      %67 = muli %65, %66 : tile<16x64xi32>
      %68 = addi %62, %67 : tile<16x64xi32>
      %69 = iota : tile<64xi32>
      %70 = reshape %69 : tile<64xi32> -> tile<1x64xi32>
      %71 = broadcast %70 : tile<1x64xi32> -> tile<16x64xi32>
      %72 = addi %68, %71 : tile<16x64xi32>
      %73 = reshape %39 : tile<i32> -> tile<1x1xi32>
      %74 = broadcast %73 : tile<1x1xi32> -> tile<16x64xi32>
      %75 = cmpi less_than_or_equal %72, %74, signed : tile<16x64xi32> -> tile<16x64xi1>
      %76 = constant <f32: -Infinity> : tile<16x64xf32>
      %77 = select %75, %58, %76 : tile<16x64xi1>, tile<16x64xf32>
      %78 = reduce %77 dim=1 identities=[-Infinity : f32] : tile<16x64xf32> -> tile<16xf32> (%79: tile<f32>, %80: tile<f32>) {
        %81 = maxf %79, %80 : tile<f32>
        yield %81 : tile<f32>
      }
      %82 = reshape %78 : tile<16xf32> -> tile<16x1xf32>
      %83 = maxf %48, %82 : tile<16x1xf32>
      %84 = broadcast %83 : tile<16x1xf32> -> tile<16x64xf32>
      %85 = subf %77, %84 rounding<nearest_even> : tile<16x64xf32>
      %86 = exp2 %85 flush_to_zero : tile<16x64xf32>
      %87 = subf %48, %83 rounding<nearest_even> : tile<16x1xf32>
      %88 = exp2 %87 flush_to_zero : tile<16x1xf32>
      %89 = reduce %86 dim=1 identities=[0.0 : f32] : tile<16x64xf32> -> tile<16xf32> (%90: tile<f32>, %91: tile<f32>) {
        %92 = addf %90, %91 rounding<nearest_even> : tile<f32>
        yield %92 : tile<f32>
      }
      %93 = reshape %89 : tile<16xf32> -> tile<16x1xf32>
      %94 = mulf %49, %88 rounding<nearest_even> : tile<16x1xf32>
      %95 = addf %94, %93 rounding<nearest_even> : tile<16x1xf32>
      %96, %97 = load_view_tko weak %21[%6, %47, %11] token=%0 : partition_view<tile=(1x64x64), padding_value = zero, tensor_view<8x?x64xbf16, strides=[8384, 64, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> tile<1x64x64xbf16>, token
      %98 = reshape %96 : tile<1x64x64xbf16> -> tile<64x64xbf16>
      %99 = ftof %86 rounding<nearest_even> : tile<16x64xf32> -> tile<16x64xbf16>
      %100 = broadcast %88 : tile<16x1xf32> -> tile<16x64xf32>
      %101 = mulf %50, %100 rounding<nearest_even> : tile<16x64xf32>
      %102 = mmaf %99, %98, %101 : tile<16x64xbf16>, tile<64x64xbf16>, tile<16x64xf32>
      continue %83, %95, %102 : tile<16x1xf32>, tile<16x1xf32>, tile<16x64xf32>
    }
    %103 = cmpi less_than %35, %37, signed : tile<i32> -> tile<i1>
    %104 = reshape %103 : tile<i1> -> tile<1x1xi1>
    %105 = broadcast %104 : tile<1x1xi1> -> tile<16x1xi1>
    %106 = constant <f32: 1.0> : tile<16x1xf32>
    %107 = select %105, %45, %106 : tile<16x1xi1>, tile<16x1xf32>
    %108 = broadcast %105 : tile<16x1xi1> -> tile<16x64xi1>
    %109 = broadcast %107 : tile<16x1xf32> -> tile<16x64xf32>
    %110 = divf %46, %109 rounding<approx> flush_to_zero : tile<16x64xf32>
    %111 = constant <f32: 0.0> : tile<16x64xf32>
    %112 = select %108, %110, %111 : tile<16x64xi1>, tile<16x64xf32>
    %113 = reshape %112 : tile<16x64xf32> -> tile<1x16x64xf32>
    %114 = assume div_by<16>, %arg3 : tile<ptr<f32>>
    %115 = make_tensor_view %114, shape = [8, 1, 64], strides = [64, 64, 1] : tensor_view<8x1x64xf32, strides=[64, 64, 1]>
    %116 = make_partition_view %115 : partition_view<tile=(1x16x64), padding_value = zero, tensor_view<8x1x64xf32, strides=[64, 64, 1]>, dim_map=[0, 1, 2]>
    %117 = store_view_tko weak %113, %116[%6, %7, %11] token=%0 : tile<1x16x64xf32>, partition_view<tile=(1x16x64), padding_value = zero, tensor_view<8x1x64xf32, strides=[64, 64, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> token
    %118 = constant <f32: 1.0> : tile<16x1xf32>
    %119 = select %105, %45, %118 : tile<16x1xi1>, tile<16x1xf32>
    %120 = log2 %119 : tile<16x1xf32>
    %121 = addf %44, %120 rounding<nearest_even> : tile<16x1xf32>
    %122 = constant <f32: -Infinity> : tile<16x1xf32>
    %123 = select %105, %121, %122 : tile<16x1xi1>, tile<16x1xf32>
    %124 = reshape %123 : tile<16x1xf32> -> tile<1x16x1xf32>
    %125 = assume div_by<16>, %arg4 : tile<ptr<f32>>
    %126 = make_tensor_view %125, shape = [8, 1, 1], strides = [1, 1, 1] : tensor_view<8x1x1xf32, strides=[1, 1, 1]>
    %127 = make_partition_view %126 : partition_view<tile=(1x16x1), padding_value = zero, tensor_view<8x1x1xf32, strides=[1, 1, 1]>, dim_map=[0, 1, 2]>
    %128 = store_view_tko weak %124, %127[%6, %7, %11] token=%117 : tile<1x16x1xf32>, partition_view<tile=(1x16x1), padding_value = zero, tensor_view<8x1x1xf32, strides=[1, 1, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> token
    return
  }
}
