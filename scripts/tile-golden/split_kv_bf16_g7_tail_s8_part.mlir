cuda_tile.module @m {
  entry @split_kv_bf16_g7_tail_s8_part(%arg0: tile<ptr<bf16>>, %arg1: tile<ptr<bf16>>, %arg2: tile<ptr<bf16>>, %arg3: tile<ptr<f32>>, %arg4: tile<ptr<f32>>, %arg5: tile<i32>) {
    %0 = make_token : token
    %1 = assume div_by<16>, %arg0 : tile<ptr<bf16>>
    %2 = make_tensor_view %1, shape = [2, 7, 128], strides = [896, 128, 1] : tensor_view<2x7x128xbf16, strides=[896, 128, 1]>
    %3 = make_partition_view %2 : partition_view<tile=(1x16x128), padding_value = zero, tensor_view<2x7x128xbf16, strides=[896, 128, 1]>, dim_map=[0, 1, 2]>
    %4, %5, %6 = get_tile_block_id : tile<i32>
    %7 = constant <i32: 8> : tile<i32>
    %8 = divi %6, %7 signed : tile<i32>
    %9, %10, %11 = get_tile_block_id : tile<i32>
    %12, %13, %14 = get_tile_block_id : tile<i32>
    %15, %16 = load_view_tko weak %3[%8, %9, %13] token=%0 : partition_view<tile=(1x16x128), padding_value = zero, tensor_view<2x7x128xbf16, strides=[896, 128, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> tile<1x16x128xbf16>, token
    %17 = reshape %15 : tile<1x16x128xbf16> -> tile<16x128xbf16>
    %18 = assume div_by<16>, %arg1 : tile<ptr<bf16>>
    %19 = make_tensor_view %18, shape = [2, %arg5, 128], strides = [41600, 128, 1] : tile<i32> -> tensor_view<2x?x128xbf16, strides=[41600, 128, 1]>
    %20 = make_partition_view %19 : partition_view<tile=(1x64x128), padding_value = zero, tensor_view<2x?x128xbf16, strides=[41600, 128, 1]>, dim_map=[0, 1, 2]>
    %21 = assume div_by<16>, %arg2 : tile<ptr<bf16>>
    %22 = make_tensor_view %21, shape = [2, %arg5, 128], strides = [41600, 128, 1] : tile<i32> -> tensor_view<2x?x128xbf16, strides=[41600, 128, 1]>
    %23 = make_partition_view %22 : partition_view<tile=(1x64x128), padding_value = zero, tensor_view<2x?x128xbf16, strides=[41600, 128, 1]>, dim_map=[0, 1, 2]>
    %24, %25, %26 = get_index_space_shape %20 : partition_view<tile=(1x64x128), padding_value = zero, tensor_view<2x?x128xbf16, strides=[41600, 128, 1]>, dim_map=[0, 1, 2]> -> tile<i32>
    %27 = constant <i32: 7> : tile<i32>
    %28 = addi %25, %27 : tile<i32>
    %29 = constant <i32: 8> : tile<i32>
    %30 = divi %28, %29 signed : tile<i32>
    %31, %32, %33 = get_tile_block_id : tile<i32>
    %34 = constant <i32: 8> : tile<i32>
    %35 = remi %33, %34 signed : tile<i32>
    %36 = muli %35, %30 : tile<i32>
    %37 = mini %36, %25 signed : tile<i32>
    %38 = addi %37, %30 : tile<i32>
    %39 = mini %38, %25 signed : tile<i32>
    %40 = constant <i32: 1> : tile<i32>
    %41 = subi %arg5, %40 : tile<i32>
    %42 = constant <f32: -Infinity> : tile<16x1xf32>
    %43 = constant <f32: 0.0> : tile<16x1xf32>
    %44 = constant <f32: 0.0> : tile<16x128xf32>
    %45 = constant <i32: 1> : tile<i32>
    %46, %47, %48 = for %49 in (%37 to %39, step %45) : tile<i32> iter_values(%50 = %42, %51 = %43, %52 = %44) -> (tile<16x1xf32>, tile<16x1xf32>, tile<16x128xf32>) {
      %53 = constant <i32: 8> : tile<i32>
      %54 = divi %6, %53 signed : tile<i32>
      %55, %56 = load_view_tko weak %20[%54, %49, %13] token=%0 : partition_view<tile=(1x64x128), padding_value = zero, tensor_view<2x?x128xbf16, strides=[41600, 128, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> tile<1x64x128xbf16>, token
      %57 = reshape %55 : tile<1x64x128xbf16> -> tile<64x128xbf16>
      %58 = permute %57 [1, 0] : tile<64x128xbf16> -> tile<128x64xbf16>
      %59 = constant <f32: 0.0> : tile<16x64xf32>
      %60 = mmaf %17, %58, %59 : tile<16x128xbf16>, tile<128x64xbf16>, tile<16x64xf32>
      %61 = constant <f32: 0.127517431974411> : tile<16x64xf32>
      %62 = mulf %60, %61 rounding<nearest_even> : tile<16x64xf32>
      %63 = constant <i32: 64> : tile<i32>
      %64 = muli %49, %63 : tile<i32>
      %65 = reshape %64 : tile<i32> -> tile<1x1xi32>
      %66 = broadcast %65 : tile<1x1xi32> -> tile<16x64xi32>
      %67 = iota : tile<16xi32>
      %68 = reshape %67 : tile<16xi32> -> tile<16x1xi32>
      %69 = broadcast %68 : tile<16x1xi32> -> tile<16x64xi32>
      %70 = constant <i32: 0> : tile<16x64xi32>
      %71 = muli %69, %70 : tile<16x64xi32>
      %72 = addi %66, %71 : tile<16x64xi32>
      %73 = iota : tile<64xi32>
      %74 = reshape %73 : tile<64xi32> -> tile<1x64xi32>
      %75 = broadcast %74 : tile<1x64xi32> -> tile<16x64xi32>
      %76 = addi %72, %75 : tile<16x64xi32>
      %77 = reshape %41 : tile<i32> -> tile<1x1xi32>
      %78 = broadcast %77 : tile<1x1xi32> -> tile<16x64xi32>
      %79 = cmpi less_than_or_equal %76, %78, signed : tile<16x64xi32> -> tile<16x64xi1>
      %80 = constant <f32: -Infinity> : tile<16x64xf32>
      %81 = select %79, %62, %80 : tile<16x64xi1>, tile<16x64xf32>
      %82 = reduce %81 dim=1 identities=[-Infinity : f32] : tile<16x64xf32> -> tile<16xf32> (%83: tile<f32>, %84: tile<f32>) {
        %85 = maxf %83, %84 : tile<f32>
        yield %85 : tile<f32>
      }
      %86 = reshape %82 : tile<16xf32> -> tile<16x1xf32>
      %87 = maxf %50, %86 : tile<16x1xf32>
      %88 = broadcast %87 : tile<16x1xf32> -> tile<16x64xf32>
      %89 = subf %81, %88 rounding<nearest_even> : tile<16x64xf32>
      %90 = exp2 %89 flush_to_zero : tile<16x64xf32>
      %91 = subf %50, %87 rounding<nearest_even> : tile<16x1xf32>
      %92 = exp2 %91 flush_to_zero : tile<16x1xf32>
      %93 = reduce %90 dim=1 identities=[0.0 : f32] : tile<16x64xf32> -> tile<16xf32> (%94: tile<f32>, %95: tile<f32>) {
        %96 = addf %94, %95 rounding<nearest_even> : tile<f32>
        yield %96 : tile<f32>
      }
      %97 = reshape %93 : tile<16xf32> -> tile<16x1xf32>
      %98 = mulf %51, %92 rounding<nearest_even> : tile<16x1xf32>
      %99 = addf %98, %97 rounding<nearest_even> : tile<16x1xf32>
      %100 = constant <i32: 8> : tile<i32>
      %101 = divi %6, %100 signed : tile<i32>
      %102, %103 = load_view_tko weak %23[%101, %49, %13] token=%0 : partition_view<tile=(1x64x128), padding_value = zero, tensor_view<2x?x128xbf16, strides=[41600, 128, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> tile<1x64x128xbf16>, token
      %104 = reshape %102 : tile<1x64x128xbf16> -> tile<64x128xbf16>
      %105 = ftof %90 rounding<nearest_even> : tile<16x64xf32> -> tile<16x64xbf16>
      %106 = broadcast %92 : tile<16x1xf32> -> tile<16x128xf32>
      %107 = mulf %52, %106 rounding<nearest_even> : tile<16x128xf32>
      %108 = mmaf %105, %104, %107 : tile<16x64xbf16>, tile<64x128xbf16>, tile<16x128xf32>
      continue %87, %99, %108 : tile<16x1xf32>, tile<16x1xf32>, tile<16x128xf32>
    }
    %109 = cmpi less_than %37, %39, signed : tile<i32> -> tile<i1>
    %110 = reshape %109 : tile<i1> -> tile<1x1xi1>
    %111 = broadcast %110 : tile<1x1xi1> -> tile<16x1xi1>
    %112 = constant <f32: 1.0> : tile<16x1xf32>
    %113 = select %111, %47, %112 : tile<16x1xi1>, tile<16x1xf32>
    %114 = broadcast %111 : tile<16x1xi1> -> tile<16x128xi1>
    %115 = broadcast %113 : tile<16x1xf32> -> tile<16x128xf32>
    %116 = divf %48, %115 rounding<approx> flush_to_zero : tile<16x128xf32>
    %117 = constant <f32: 0.0> : tile<16x128xf32>
    %118 = select %114, %116, %117 : tile<16x128xi1>, tile<16x128xf32>
    %119 = reshape %118 : tile<16x128xf32> -> tile<1x16x128xf32>
    %120 = assume div_by<16>, %arg3 : tile<ptr<f32>>
    %121 = make_tensor_view %120, shape = [16, 7, 128], strides = [896, 128, 1] : tensor_view<16x7x128xf32, strides=[896, 128, 1]>
    %122 = make_partition_view %121 : partition_view<tile=(1x16x128), padding_value = zero, tensor_view<16x7x128xf32, strides=[896, 128, 1]>, dim_map=[0, 1, 2]>
    %123 = store_view_tko weak %119, %122[%6, %9, %13] token=%0 : tile<1x16x128xf32>, partition_view<tile=(1x16x128), padding_value = zero, tensor_view<16x7x128xf32, strides=[896, 128, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> token
    %124 = constant <f32: 1.0> : tile<16x1xf32>
    %125 = select %111, %47, %124 : tile<16x1xi1>, tile<16x1xf32>
    %126 = log2 %125 : tile<16x1xf32>
    %127 = addf %46, %126 rounding<nearest_even> : tile<16x1xf32>
    %128 = constant <f32: -Infinity> : tile<16x1xf32>
    %129 = select %111, %127, %128 : tile<16x1xi1>, tile<16x1xf32>
    %130 = reshape %129 : tile<16x1xf32> -> tile<1x16x1xf32>
    %131 = assume div_by<16>, %arg4 : tile<ptr<f32>>
    %132 = make_tensor_view %131, shape = [16, 7, 1], strides = [7, 1, 1] : tensor_view<16x7x1xf32, strides=[7, 1, 1]>
    %133 = make_partition_view %132 : partition_view<tile=(1x16x1), padding_value = zero, tensor_view<16x7x1xf32, strides=[7, 1, 1]>, dim_map=[0, 1, 2]>
    %134 = store_view_tko weak %130, %133[%6, %9, %13] token=%123 : tile<1x16x1xf32>, partition_view<tile=(1x16x1), padding_value = zero, tensor_view<16x7x1xf32, strides=[7, 1, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> token
    return
  }
}
