cuda_tile.module @m {
  entry @causal_gqa_fa_bf16_mqa_dec(%arg0: tile<ptr<bf16>>, %arg1: tile<ptr<bf16>>, %arg2: tile<ptr<bf16>>, %arg3: tile<ptr<bf16>>, %arg4: tile<f32>, %arg5: tile<i32>) {
    %0 = make_token : token
    %1 = assume div_by<16>, %arg0 : tile<ptr<bf16>>
    %2 = make_tensor_view %1, shape = [8, 1, 128], strides = [128, 128, 1] : tensor_view<8x1x128xbf16, strides=[128, 128, 1]>
    %3 = make_partition_view %2 : partition_view<tile=(1x64x128), padding_value = zero, tensor_view<8x1x128xbf16, strides=[128, 128, 1]>, dim_map=[0, 1, 2]>
    %4, %5, %6 = get_tile_block_id : tile<i32>
    %7, %8, %9 = get_tile_block_id : tile<i32>
    %10, %11, %12 = get_tile_block_id : tile<i32>
    %13, %14 = load_view_tko weak %3[%6, %7, %11] token=%0 : partition_view<tile=(1x64x128), padding_value = zero, tensor_view<8x1x128xbf16, strides=[128, 128, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> tile<1x64x128xbf16>, token
    %15 = reshape %13 : tile<1x64x128xbf16> -> tile<64x128xbf16>
    %16 = constant <f32: 1.4426950216293335> : tile<f32>
    %17 = mulf %arg4, %16 rounding<nearest_even> : tile<f32>
    %18 = assume div_by<16>, %arg1 : tile<ptr<bf16>>
    %19 = make_tensor_view %18, shape = [2, %arg5, 128], strides = [24704, 128, 1] : tile<i32> -> tensor_view<2x?x128xbf16, strides=[24704, 128, 1]>
    %20 = make_partition_view %19 : partition_view<tile=(1x64x128), padding_value = zero, tensor_view<2x?x128xbf16, strides=[24704, 128, 1]>, dim_map=[0, 1, 2]>
    %21 = assume div_by<16>, %arg2 : tile<ptr<bf16>>
    %22 = make_tensor_view %21, shape = [2, %arg5, 128], strides = [24704, 128, 1] : tile<i32> -> tensor_view<2x?x128xbf16, strides=[24704, 128, 1]>
    %23 = make_partition_view %22 : partition_view<tile=(1x64x128), padding_value = zero, tensor_view<2x?x128xbf16, strides=[24704, 128, 1]>, dim_map=[0, 1, 2]>
    %24, %25, %26 = get_index_space_shape %20 : partition_view<tile=(1x64x128), padding_value = zero, tensor_view<2x?x128xbf16, strides=[24704, 128, 1]>, dim_map=[0, 1, 2]> -> tile<i32>
    %27, %28, %29 = get_tile_block_id : tile<i32>
    %30 = constant <i32: 1> : tile<i32>
    %31 = addi %27, %30 : tile<i32>
    %32 = constant <i32: 64> : tile<i32>
    %33 = muli %31, %32 : tile<i32>
    %34 = constant <i32: 1> : tile<i32>
    %35 = subi %arg5, %34 : tile<i32>
    %36 = addi %33, %35 : tile<i32>
    %37 = constant <i32: 63> : tile<i32>
    %38 = addi %36, %37 : tile<i32>
    %39 = constant <i32: 64> : tile<i32>
    %40 = divi %38, %39 signed : tile<i32>
    %41 = mini %25, %40 signed : tile<i32>
    %42 = constant <i32: 1> : tile<i32>
    %43 = subi %arg5, %42 : tile<i32>
    %44, %45, %46 = get_tile_block_id : tile<i32>
    %47 = constant <i32: 64> : tile<i32>
    %48 = muli %44, %47 : tile<i32>
    %49 = reshape %48 : tile<i32> -> tile<1x1xi32>
    %50 = broadcast %49 : tile<1x1xi32> -> tile<64x1xi32>
    %51 = iota : tile<64xi32>
    %52 = reshape %51 : tile<64xi32> -> tile<64x1xi32>
    %53 = addi %50, %52 : tile<64x1xi32>
    %54 = iota : tile<1xi32>
    %55 = reshape %54 : tile<1xi32> -> tile<1x1xi32>
    %56 = broadcast %55 : tile<1x1xi32> -> tile<64x1xi32>
    %57 = constant <i32: 0> : tile<64x1xi32>
    %58 = muli %56, %57 : tile<64x1xi32>
    %59 = addi %53, %58 : tile<64x1xi32>
    %60 = constant <i32: 1> : tile<i32>
    %61 = subi %arg5, %60 : tile<i32>
    %62 = reshape %61 : tile<i32> -> tile<1x1xi32>
    %63 = broadcast %62 : tile<1x1xi32> -> tile<64x1xi32>
    %64 = addi %59, %63 : tile<64x1xi32>
    %65 = reshape %43 : tile<i32> -> tile<1x1xi32>
    %66 = broadcast %65 : tile<1x1xi32> -> tile<64x1xi32>
    %67 = mini %64, %66 signed : tile<64x1xi32>
    %68 = constant <f32: -Infinity> : tile<64x1xf32>
    %69 = constant <f32: 0.0> : tile<64x1xf32>
    %70 = constant <f32: 0.0> : tile<64x128xf32>
    %71 = constant <i32: 0> : tile<i32>
    %72 = constant <i32: 1> : tile<i32>
    %73, %74, %75 = for %76 in (%71 to %41, step %72) : tile<i32> iter_values(%77 = %68, %78 = %69, %79 = %70) -> (tile<64x1xf32>, tile<64x1xf32>, tile<64x128xf32>) {
      %80 = constant <i32: 4> : tile<i32>
      %81 = divi %6, %80 signed : tile<i32>
      %82, %83 = load_view_tko weak %20[%81, %76, %11] token=%0 : partition_view<tile=(1x64x128), padding_value = zero, tensor_view<2x?x128xbf16, strides=[24704, 128, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> tile<1x64x128xbf16>, token
      %84 = reshape %82 : tile<1x64x128xbf16> -> tile<64x128xbf16>
      %85 = permute %84 [1, 0] : tile<64x128xbf16> -> tile<128x64xbf16>
      %86 = constant <f32: 0.0> : tile<64x64xf32>
      %87 = mmaf %15, %85, %86 : tile<64x128xbf16>, tile<128x64xbf16>, tile<64x64xf32>
      %88 = reshape %17 : tile<f32> -> tile<1x1xf32>
      %89 = broadcast %88 : tile<1x1xf32> -> tile<64x64xf32>
      %90 = mulf %87, %89 rounding<nearest_even> : tile<64x64xf32>
      %91 = constant <i32: 64> : tile<i32>
      %92 = muli %76, %91 : tile<i32>
      %93 = reshape %92 : tile<i32> -> tile<1x1xi32>
      %94 = broadcast %93 : tile<1x1xi32> -> tile<64x64xi32>
      %95 = iota : tile<64xi32>
      %96 = reshape %95 : tile<64xi32> -> tile<64x1xi32>
      %97 = broadcast %96 : tile<64x1xi32> -> tile<64x64xi32>
      %98 = constant <i32: 0> : tile<64x64xi32>
      %99 = muli %97, %98 : tile<64x64xi32>
      %100 = addi %94, %99 : tile<64x64xi32>
      %101 = iota : tile<64xi32>
      %102 = reshape %101 : tile<64xi32> -> tile<1x64xi32>
      %103 = broadcast %102 : tile<1x64xi32> -> tile<64x64xi32>
      %104 = addi %100, %103 : tile<64x64xi32>
      %105 = broadcast %67 : tile<64x1xi32> -> tile<64x64xi32>
      %106 = cmpi less_than_or_equal %104, %105, signed : tile<64x64xi32> -> tile<64x64xi1>
      %107 = constant <f32: -Infinity> : tile<64x64xf32>
      %108 = select %106, %90, %107 : tile<64x64xi1>, tile<64x64xf32>
      %109 = reduce %108 dim=1 identities=[-Infinity : f32] : tile<64x64xf32> -> tile<64xf32> (%110: tile<f32>, %111: tile<f32>) {
        %112 = maxf %110, %111 : tile<f32>
        yield %112 : tile<f32>
      }
      %113 = reshape %109 : tile<64xf32> -> tile<64x1xf32>
      %114 = maxf %77, %113 : tile<64x1xf32>
      %115 = broadcast %114 : tile<64x1xf32> -> tile<64x64xf32>
      %116 = subf %108, %115 rounding<nearest_even> : tile<64x64xf32>
      %117 = exp2 %116 flush_to_zero : tile<64x64xf32>
      %118 = subf %77, %114 rounding<nearest_even> : tile<64x1xf32>
      %119 = exp2 %118 flush_to_zero : tile<64x1xf32>
      %120 = reduce %117 dim=1 identities=[0.0 : f32] : tile<64x64xf32> -> tile<64xf32> (%121: tile<f32>, %122: tile<f32>) {
        %123 = addf %121, %122 rounding<nearest_even> : tile<f32>
        yield %123 : tile<f32>
      }
      %124 = reshape %120 : tile<64xf32> -> tile<64x1xf32>
      %125 = mulf %78, %119 rounding<nearest_even> : tile<64x1xf32>
      %126 = addf %125, %124 rounding<nearest_even> : tile<64x1xf32>
      %127 = constant <i32: 4> : tile<i32>
      %128 = divi %6, %127 signed : tile<i32>
      %129, %130 = load_view_tko weak %23[%128, %76, %11] token=%0 : partition_view<tile=(1x64x128), padding_value = zero, tensor_view<2x?x128xbf16, strides=[24704, 128, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> tile<1x64x128xbf16>, token
      %131 = reshape %129 : tile<1x64x128xbf16> -> tile<64x128xbf16>
      %132 = ftof %117 rounding<nearest_even> : tile<64x64xf32> -> tile<64x64xbf16>
      %133 = broadcast %119 : tile<64x1xf32> -> tile<64x128xf32>
      %134 = mulf %79, %133 rounding<nearest_even> : tile<64x128xf32>
      %135 = mmaf %132, %131, %134 : tile<64x64xbf16>, tile<64x128xbf16>, tile<64x128xf32>
      continue %114, %126, %135 : tile<64x1xf32>, tile<64x1xf32>, tile<64x128xf32>
    }
    %136 = broadcast %74 : tile<64x1xf32> -> tile<64x128xf32>
    %137 = divf %75, %136 rounding<approx> flush_to_zero : tile<64x128xf32>
    %138 = ftof %137 rounding<nearest_even> : tile<64x128xf32> -> tile<64x128xbf16>
    %139 = reshape %138 : tile<64x128xbf16> -> tile<1x64x128xbf16>
    %140 = assume div_by<16>, %arg3 : tile<ptr<bf16>>
    %141 = make_tensor_view %140, shape = [8, 1, 128], strides = [128, 128, 1] : tensor_view<8x1x128xbf16, strides=[128, 128, 1]>
    %142 = make_partition_view %141 : partition_view<tile=(1x64x128), padding_value = zero, tensor_view<8x1x128xbf16, strides=[128, 128, 1]>, dim_map=[0, 1, 2]>
    %143 = store_view_tko weak %139, %142[%6, %7, %11] token=%0 : tile<1x64x128xbf16>, partition_view<tile=(1x64x128), padding_value = zero, tensor_view<8x1x128xbf16, strides=[128, 128, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> token
    return
  }
}
