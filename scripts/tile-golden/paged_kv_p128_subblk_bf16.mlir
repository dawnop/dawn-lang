cuda_tile.module @m {
  entry @paged_kv_p128_subblk_bf16(%arg0: tile<ptr<bf16>>, %arg1: tile<ptr<bf16>>, %arg2: tile<ptr<i32>>, %arg3: tile<ptr<i32>>, %arg4: tile<ptr<f32>>, %arg5: tile<ptr<f32>>) {
    %0 = make_token : token
    %1 = assume div_by<16>, %arg0 : tile<ptr<bf16>>
    %2 = make_tensor_view %1, shape = [4, 4, 64], strides = [256, 64, 1] : tensor_view<4x4x64xbf16, strides=[256, 64, 1]>
    %3 = make_partition_view %2 : partition_view<tile=(1x16x64), padding_value = zero, tensor_view<4x4x64xbf16, strides=[256, 64, 1]>, dim_map=[0, 1, 2]>
    %4, %5, %6 = get_tile_block_id : tile<i32>
    %7 = constant <i32: 4> : tile<i32>
    %8 = divi %6, %7 signed : tile<i32>
    %9, %10, %11 = get_tile_block_id : tile<i32>
    %12, %13, %14 = get_tile_block_id : tile<i32>
    %15, %16 = load_view_tko weak %3[%8, %9, %13] token=%0 : partition_view<tile=(1x16x64), padding_value = zero, tensor_view<4x4x64xbf16, strides=[256, 64, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> tile<1x16x64xbf16>, token
    %17 = reshape %15 : tile<1x16x64xbf16> -> tile<16x64xbf16>
    %18, %19, %20 = get_tile_block_id : tile<i32>
    %21 = constant <i32: 4> : tile<i32>
    %22 = divi %20, %21 signed : tile<i32>
    %23 = constant <i32: 4> : tile<i32>
    %24 = remi %20, %23 signed : tile<i32>
    %25 = constant <i32: 2> : tile<i32>
    %26 = remi %22, %25 signed : tile<i32>
    %27 = assume div_by<16>, %arg3 : tile<ptr<i32>>
    %28 = make_tensor_view %27, shape = [2], strides = [1] : tensor_view<2xi32, strides=[1]>
    %29 = make_partition_view %28 : partition_view<tile=(1), padding_value = zero, tensor_view<2xi32, strides=[1]>, dim_map=[0]>
    %30 = constant <i32: 8> : tile<i32>
    %31 = divi %6, %30 signed : tile<i32>
    %32, %33 = load_view_tko weak %29[%31] token=%0 : partition_view<tile=(1), padding_value = zero, tensor_view<2xi32, strides=[1]>, dim_map=[0]>, tile<i32> -> tile<1xi32>, token
    %34 = reshape %32 : tile<1xi32> -> tile<i32>
    %35 = constant <i32: 63> : tile<i32>
    %36 = addi %34, %35 : tile<i32>
    %37 = constant <i32: 64> : tile<i32>
    %38 = divi %36, %37 signed : tile<i32>
    %39 = constant <i32: 3> : tile<i32>
    %40 = addi %38, %39 : tile<i32>
    %41 = constant <i32: 4> : tile<i32>
    %42 = divi %40, %41 signed : tile<i32>
    %43 = muli %24, %42 : tile<i32>
    %44 = mini %43, %38 signed : tile<i32>
    %45 = addi %44, %42 : tile<i32>
    %46 = mini %45, %38 signed : tile<i32>
    %47 = constant <f32: -Infinity> : tile<16x1xf32>
    %48 = constant <f32: 0.0> : tile<16x1xf32>
    %49 = constant <f32: 0.0> : tile<16x64xf32>
    %50 = constant <i32: 1> : tile<i32>
    %51, %52, %53 = for %54 in (%44 to %46, step %50) : tile<i32> iter_values(%55 = %47, %56 = %48, %57 = %49) -> (tile<16x1xf32>, tile<16x1xf32>, tile<16x64xf32>) {
      %58 = constant <i32: 2> : tile<i32>
      %59 = divi %54, %58 signed : tile<i32>
      %60 = constant <i32: 2> : tile<i32>
      %61 = remi %54, %60 signed : tile<i32>
      %62 = assume div_by<16>, %arg2 : tile<ptr<i32>>
      %63 = make_tensor_view %62, shape = [2, 4], strides = [4, 1] : tensor_view<2x4xi32, strides=[4, 1]>
      %64 = make_partition_view %63 : partition_view<tile=(1x1), padding_value = zero, tensor_view<2x4xi32, strides=[4, 1]>, dim_map=[0, 1]>
      %65 = constant <i32: 8> : tile<i32>
      %66 = divi %6, %65 signed : tile<i32>
      %67, %68 = load_view_tko weak %64[%66, %59] token=%0 : partition_view<tile=(1x1), padding_value = zero, tensor_view<2x4xi32, strides=[4, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1xi32>, token
      %69 = reshape %67 : tile<1x1xi32> -> tile<i32>
      %70 = constant <i32: 2> : tile<i32>
      %71 = muli %69, %70 : tile<i32>
      %72 = addi %71, %26 : tile<i32>
      %73 = constant <i32: 32> : tile<i32>
      %74 = addi %72, %73 : tile<i32>
      %75 = assume div_by<16>, %arg1 : tile<ptr<bf16>>
      %76 = make_tensor_view %75, shape = [64, 128, 64], strides = [8192, 64, 1] : tensor_view<64x128x64xbf16, strides=[8192, 64, 1]>
      %77 = make_partition_view %76 : partition_view<tile=(1x64x64), padding_value = zero, tensor_view<64x128x64xbf16, strides=[8192, 64, 1]>, dim_map=[0, 1, 2]>
      %78, %79 = load_view_tko weak %77[%72, %61, %13] token=%0 : partition_view<tile=(1x64x64), padding_value = zero, tensor_view<64x128x64xbf16, strides=[8192, 64, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> tile<1x64x64xbf16>, token
      %80 = reshape %78 : tile<1x64x64xbf16> -> tile<64x64xbf16>
      %81, %82 = load_view_tko weak %77[%74, %61, %13] token=%0 : partition_view<tile=(1x64x64), padding_value = zero, tensor_view<64x128x64xbf16, strides=[8192, 64, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> tile<1x64x64xbf16>, token
      %83 = reshape %81 : tile<1x64x64xbf16> -> tile<64x64xbf16>
      %84 = permute %80 [1, 0] : tile<64x64xbf16> -> tile<64x64xbf16>
      %85 = constant <f32: 0.0> : tile<16x64xf32>
      %86 = mmaf %17, %84, %85 : tile<16x64xbf16>, tile<64x64xbf16>, tile<16x64xf32>
      %87 = constant <f32: 0.1803368777036667> : tile<16x64xf32>
      %88 = mulf %86, %87 rounding<nearest_even> : tile<16x64xf32>
      %89 = constant <i32: 64> : tile<i32>
      %90 = muli %54, %89 : tile<i32>
      %91 = reshape %90 : tile<i32> -> tile<1x1xi32>
      %92 = broadcast %91 : tile<1x1xi32> -> tile<16x64xi32>
      %93 = iota : tile<16xi32>
      %94 = reshape %93 : tile<16xi32> -> tile<16x1xi32>
      %95 = broadcast %94 : tile<16x1xi32> -> tile<16x64xi32>
      %96 = constant <i32: 0> : tile<16x64xi32>
      %97 = muli %95, %96 : tile<16x64xi32>
      %98 = addi %92, %97 : tile<16x64xi32>
      %99 = iota : tile<64xi32>
      %100 = reshape %99 : tile<64xi32> -> tile<1x64xi32>
      %101 = broadcast %100 : tile<1x64xi32> -> tile<16x64xi32>
      %102 = addi %98, %101 : tile<16x64xi32>
      %103 = reshape %34 : tile<i32> -> tile<1x1xi32>
      %104 = broadcast %103 : tile<1x1xi32> -> tile<16x64xi32>
      %105 = cmpi less_than %102, %104, signed : tile<16x64xi32> -> tile<16x64xi1>
      %106 = constant <f32: -Infinity> : tile<16x64xf32>
      %107 = select %105, %88, %106 : tile<16x64xi1>, tile<16x64xf32>
      %108 = reduce %107 dim=1 identities=[-Infinity : f32] : tile<16x64xf32> -> tile<16xf32> (%109: tile<f32>, %110: tile<f32>) {
        %111 = maxf %109, %110 : tile<f32>
        yield %111 : tile<f32>
      }
      %112 = reshape %108 : tile<16xf32> -> tile<16x1xf32>
      %113 = maxf %55, %112 : tile<16x1xf32>
      %114 = broadcast %113 : tile<16x1xf32> -> tile<16x64xf32>
      %115 = subf %107, %114 rounding<nearest_even> : tile<16x64xf32>
      %116 = exp2 %115 flush_to_zero : tile<16x64xf32>
      %117 = subf %55, %113 rounding<nearest_even> : tile<16x1xf32>
      %118 = exp2 %117 flush_to_zero : tile<16x1xf32>
      %119 = mulf %56, %118 rounding<nearest_even> : tile<16x1xf32>
      %120 = reduce %116 dim=1 identities=[0.0 : f32] : tile<16x64xf32> -> tile<16xf32> (%121: tile<f32>, %122: tile<f32>) {
        %123 = addf %121, %122 rounding<nearest_even> : tile<f32>
        yield %123 : tile<f32>
      }
      %124 = reshape %120 : tile<16xf32> -> tile<16x1xf32>
      %125 = addf %119, %124 rounding<nearest_even> : tile<16x1xf32>
      %126 = ftof %116 rounding<nearest_even> : tile<16x64xf32> -> tile<16x64xbf16>
      %127 = broadcast %118 : tile<16x1xf32> -> tile<16x64xf32>
      %128 = mulf %57, %127 rounding<nearest_even> : tile<16x64xf32>
      %129 = mmaf %126, %83, %128 : tile<16x64xbf16>, tile<64x64xbf16>, tile<16x64xf32>
      continue %113, %125, %129 : tile<16x1xf32>, tile<16x1xf32>, tile<16x64xf32>
    }
    %130 = cmpi less_than %44, %46, signed : tile<i32> -> tile<i1>
    %131 = reshape %130 : tile<i1> -> tile<1x1xi1>
    %132 = broadcast %131 : tile<1x1xi1> -> tile<16x1xi1>
    %133 = constant <f32: 1.0> : tile<16x1xf32>
    %134 = select %132, %52, %133 : tile<16x1xi1>, tile<16x1xf32>
    %135 = broadcast %132 : tile<16x1xi1> -> tile<16x64xi1>
    %136 = broadcast %134 : tile<16x1xf32> -> tile<16x64xf32>
    %137 = divf %53, %136 rounding<approx> flush_to_zero : tile<16x64xf32>
    %138 = constant <f32: 0.0> : tile<16x64xf32>
    %139 = select %135, %137, %138 : tile<16x64xi1>, tile<16x64xf32>
    %140 = reshape %139 : tile<16x64xf32> -> tile<1x16x64xf32>
    %141 = assume div_by<16>, %arg4 : tile<ptr<f32>>
    %142 = make_tensor_view %141, shape = [16, 4, 64], strides = [256, 64, 1] : tensor_view<16x4x64xf32, strides=[256, 64, 1]>
    %143 = make_partition_view %142 : partition_view<tile=(1x16x64), padding_value = zero, tensor_view<16x4x64xf32, strides=[256, 64, 1]>, dim_map=[0, 1, 2]>
    %144 = store_view_tko weak %140, %143[%6, %9, %13] token=%0 : tile<1x16x64xf32>, partition_view<tile=(1x16x64), padding_value = zero, tensor_view<16x4x64xf32, strides=[256, 64, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> token
    %145 = constant <f32: 1.0> : tile<16x1xf32>
    %146 = select %132, %52, %145 : tile<16x1xi1>, tile<16x1xf32>
    %147 = log2 %146 : tile<16x1xf32>
    %148 = addf %51, %147 rounding<nearest_even> : tile<16x1xf32>
    %149 = constant <f32: -Infinity> : tile<16x1xf32>
    %150 = select %132, %148, %149 : tile<16x1xi1>, tile<16x1xf32>
    %151 = reshape %150 : tile<16x1xf32> -> tile<1x16x1xf32>
    %152 = assume div_by<16>, %arg5 : tile<ptr<f32>>
    %153 = make_tensor_view %152, shape = [16, 4, 1], strides = [4, 1, 1] : tensor_view<16x4x1xf32, strides=[4, 1, 1]>
    %154 = make_partition_view %153 : partition_view<tile=(1x16x1), padding_value = zero, tensor_view<16x4x1xf32, strides=[4, 1, 1]>, dim_map=[0, 1, 2]>
    %155 = store_view_tko weak %151, %154[%6, %9, %13] token=%144 : tile<1x16x1xf32>, partition_view<tile=(1x16x1), padding_value = zero, tensor_view<16x4x1xf32, strides=[4, 1, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> token
    return
  }
}
