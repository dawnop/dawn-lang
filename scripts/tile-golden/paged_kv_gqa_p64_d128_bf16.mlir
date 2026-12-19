cuda_tile.module @m {
  entry @paged_kv_gqa_p64_d128_bf16(%arg0: tile<ptr<bf16>>, %arg1: tile<ptr<bf16>>, %arg2: tile<ptr<i32>>, %arg3: tile<ptr<i32>>, %arg4: tile<ptr<f32>>, %arg5: tile<ptr<f32>>) {
    %0 = make_token : token
    %1 = assume div_by<16>, %arg0 : tile<ptr<bf16>>
    %2 = make_tensor_view %1, shape = [8, 8, 128], strides = [1024, 128, 1] : tensor_view<8x8x128xbf16, strides=[1024, 128, 1]>
    %3 = make_partition_view %2 : partition_view<tile=(1x16x128), padding_value = zero, tensor_view<8x8x128xbf16, strides=[1024, 128, 1]>, dim_map=[0, 1, 2]>
    %4, %5, %6 = get_tile_block_id : tile<i32>
    %7 = constant <i32: 16> : tile<i32>
    %8 = divi %6, %7 signed : tile<i32>
    %9, %10, %11 = get_tile_block_id : tile<i32>
    %12, %13, %14 = get_tile_block_id : tile<i32>
    %15, %16 = load_view_tko weak %3[%8, %9, %13] token=%0 : partition_view<tile=(1x16x128), padding_value = zero, tensor_view<8x8x128xbf16, strides=[1024, 128, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> tile<1x16x128xbf16>, token
    %17 = reshape %15 : tile<1x16x128xbf16> -> tile<16x128xbf16>
    %18, %19, %20 = get_tile_block_id : tile<i32>
    %21 = constant <i32: 16> : tile<i32>
    %22 = divi %20, %21 signed : tile<i32>
    %23 = constant <i32: 16> : tile<i32>
    %24 = remi %20, %23 signed : tile<i32>
    %25 = constant <i32: 8> : tile<i32>
    %26 = remi %22, %25 signed : tile<i32>
    %27 = assume div_by<16>, %arg3 : tile<ptr<i32>>
    %28 = make_tensor_view %27, shape = [1], strides = [1] : tensor_view<1xi32, strides=[1]>
    %29 = make_partition_view %28 : partition_view<tile=(1), padding_value = zero, tensor_view<1xi32, strides=[1]>, dim_map=[0]>
    %30 = constant <i32: 128> : tile<i32>
    %31 = divi %6, %30 signed : tile<i32>
    %32, %33 = load_view_tko weak %29[%31] token=%0 : partition_view<tile=(1), padding_value = zero, tensor_view<1xi32, strides=[1]>, dim_map=[0]>, tile<i32> -> tile<1xi32>, token
    %34 = reshape %32 : tile<1xi32> -> tile<i32>
    %35 = constant <i32: 63> : tile<i32>
    %36 = addi %34, %35 : tile<i32>
    %37 = constant <i32: 64> : tile<i32>
    %38 = divi %36, %37 signed : tile<i32>
    %39 = constant <i32: 15> : tile<i32>
    %40 = addi %38, %39 : tile<i32>
    %41 = constant <i32: 16> : tile<i32>
    %42 = divi %40, %41 signed : tile<i32>
    %43 = muli %24, %42 : tile<i32>
    %44 = mini %43, %38 signed : tile<i32>
    %45 = addi %44, %42 : tile<i32>
    %46 = mini %45, %38 signed : tile<i32>
    %47 = constant <f32: -Infinity> : tile<16x1xf32>
    %48 = constant <f32: 0.0> : tile<16x1xf32>
    %49 = constant <f32: 0.0> : tile<16x128xf32>
    %50 = constant <i32: 1> : tile<i32>
    %51, %52, %53 = for %54 in (%44 to %46, step %50) : tile<i32> iter_values(%55 = %47, %56 = %48, %57 = %49) -> (tile<16x1xf32>, tile<16x1xf32>, tile<16x128xf32>) {
      %58 = constant <i32: 0> : tile<i32>
      %59 = assume div_by<16>, %arg2 : tile<ptr<i32>>
      %60 = make_tensor_view %59, shape = [1, 32], strides = [32, 1] : tensor_view<1x32xi32, strides=[32, 1]>
      %61 = make_partition_view %60 : partition_view<tile=(1x1), padding_value = zero, tensor_view<1x32xi32, strides=[32, 1]>, dim_map=[0, 1]>
      %62 = constant <i32: 128> : tile<i32>
      %63 = divi %6, %62 signed : tile<i32>
      %64, %65 = load_view_tko weak %61[%63, %54] token=%0 : partition_view<tile=(1x1), padding_value = zero, tensor_view<1x32xi32, strides=[32, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1xi32>, token
      %66 = reshape %64 : tile<1x1xi32> -> tile<i32>
      %67 = constant <i32: 8> : tile<i32>
      %68 = muli %66, %67 : tile<i32>
      %69 = addi %68, %26 : tile<i32>
      %70 = constant <i32: 512> : tile<i32>
      %71 = addi %69, %70 : tile<i32>
      %72 = assume div_by<16>, %arg1 : tile<ptr<bf16>>
      %73 = make_tensor_view %72, shape = [1024, 64, 128], strides = [8192, 128, 1] : tensor_view<1024x64x128xbf16, strides=[8192, 128, 1]>
      %74 = make_partition_view %73 : partition_view<tile=(1x64x128), padding_value = zero, tensor_view<1024x64x128xbf16, strides=[8192, 128, 1]>, dim_map=[0, 1, 2]>
      %75, %76 = load_view_tko weak %74[%69, %58, %13] token=%0 : partition_view<tile=(1x64x128), padding_value = zero, tensor_view<1024x64x128xbf16, strides=[8192, 128, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> tile<1x64x128xbf16>, token
      %77 = reshape %75 : tile<1x64x128xbf16> -> tile<64x128xbf16>
      %78, %79 = load_view_tko weak %74[%71, %58, %13] token=%0 : partition_view<tile=(1x64x128), padding_value = zero, tensor_view<1024x64x128xbf16, strides=[8192, 128, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> tile<1x64x128xbf16>, token
      %80 = reshape %78 : tile<1x64x128xbf16> -> tile<64x128xbf16>
      %81 = permute %77 [1, 0] : tile<64x128xbf16> -> tile<128x64xbf16>
      %82 = constant <f32: 0.0> : tile<16x64xf32>
      %83 = mmaf %17, %81, %82 : tile<16x128xbf16>, tile<128x64xbf16>, tile<16x64xf32>
      %84 = constant <f32: 0.127517431974411> : tile<16x64xf32>
      %85 = mulf %83, %84 rounding<nearest_even> : tile<16x64xf32>
      %86 = constant <i32: 64> : tile<i32>
      %87 = muli %54, %86 : tile<i32>
      %88 = reshape %87 : tile<i32> -> tile<1x1xi32>
      %89 = broadcast %88 : tile<1x1xi32> -> tile<16x64xi32>
      %90 = iota : tile<16xi32>
      %91 = reshape %90 : tile<16xi32> -> tile<16x1xi32>
      %92 = broadcast %91 : tile<16x1xi32> -> tile<16x64xi32>
      %93 = constant <i32: 0> : tile<16x64xi32>
      %94 = muli %92, %93 : tile<16x64xi32>
      %95 = addi %89, %94 : tile<16x64xi32>
      %96 = iota : tile<64xi32>
      %97 = reshape %96 : tile<64xi32> -> tile<1x64xi32>
      %98 = broadcast %97 : tile<1x64xi32> -> tile<16x64xi32>
      %99 = addi %95, %98 : tile<16x64xi32>
      %100 = reshape %34 : tile<i32> -> tile<1x1xi32>
      %101 = broadcast %100 : tile<1x1xi32> -> tile<16x64xi32>
      %102 = cmpi less_than %99, %101, signed : tile<16x64xi32> -> tile<16x64xi1>
      %103 = constant <f32: -Infinity> : tile<16x64xf32>
      %104 = select %102, %85, %103 : tile<16x64xi1>, tile<16x64xf32>
      %105 = reduce %104 dim=1 identities=[-Infinity : f32] : tile<16x64xf32> -> tile<16xf32> (%106: tile<f32>, %107: tile<f32>) {
        %108 = maxf %106, %107 : tile<f32>
        yield %108 : tile<f32>
      }
      %109 = reshape %105 : tile<16xf32> -> tile<16x1xf32>
      %110 = maxf %55, %109 : tile<16x1xf32>
      %111 = broadcast %110 : tile<16x1xf32> -> tile<16x64xf32>
      %112 = subf %104, %111 rounding<nearest_even> : tile<16x64xf32>
      %113 = exp2 %112 flush_to_zero : tile<16x64xf32>
      %114 = subf %55, %110 rounding<nearest_even> : tile<16x1xf32>
      %115 = exp2 %114 flush_to_zero : tile<16x1xf32>
      %116 = mulf %56, %115 rounding<nearest_even> : tile<16x1xf32>
      %117 = reduce %113 dim=1 identities=[0.0 : f32] : tile<16x64xf32> -> tile<16xf32> (%118: tile<f32>, %119: tile<f32>) {
        %120 = addf %118, %119 rounding<nearest_even> : tile<f32>
        yield %120 : tile<f32>
      }
      %121 = reshape %117 : tile<16xf32> -> tile<16x1xf32>
      %122 = addf %116, %121 rounding<nearest_even> : tile<16x1xf32>
      %123 = ftof %113 rounding<nearest_even> : tile<16x64xf32> -> tile<16x64xbf16>
      %124 = broadcast %115 : tile<16x1xf32> -> tile<16x128xf32>
      %125 = mulf %57, %124 rounding<nearest_even> : tile<16x128xf32>
      %126 = mmaf %123, %80, %125 : tile<16x64xbf16>, tile<64x128xbf16>, tile<16x128xf32>
      continue %110, %122, %126 : tile<16x1xf32>, tile<16x1xf32>, tile<16x128xf32>
    }
    %127 = cmpi less_than %44, %46, signed : tile<i32> -> tile<i1>
    %128 = reshape %127 : tile<i1> -> tile<1x1xi1>
    %129 = broadcast %128 : tile<1x1xi1> -> tile<16x1xi1>
    %130 = constant <f32: 1.0> : tile<16x1xf32>
    %131 = select %129, %52, %130 : tile<16x1xi1>, tile<16x1xf32>
    %132 = broadcast %129 : tile<16x1xi1> -> tile<16x128xi1>
    %133 = broadcast %131 : tile<16x1xf32> -> tile<16x128xf32>
    %134 = divf %53, %133 rounding<approx> flush_to_zero : tile<16x128xf32>
    %135 = constant <f32: 0.0> : tile<16x128xf32>
    %136 = select %132, %134, %135 : tile<16x128xi1>, tile<16x128xf32>
    %137 = reshape %136 : tile<16x128xf32> -> tile<1x16x128xf32>
    %138 = assume div_by<16>, %arg4 : tile<ptr<f32>>
    %139 = make_tensor_view %138, shape = [128, 8, 128], strides = [1024, 128, 1] : tensor_view<128x8x128xf32, strides=[1024, 128, 1]>
    %140 = make_partition_view %139 : partition_view<tile=(1x16x128), padding_value = zero, tensor_view<128x8x128xf32, strides=[1024, 128, 1]>, dim_map=[0, 1, 2]>
    %141 = store_view_tko weak %137, %140[%6, %9, %13] token=%0 : tile<1x16x128xf32>, partition_view<tile=(1x16x128), padding_value = zero, tensor_view<128x8x128xf32, strides=[1024, 128, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> token
    %142 = constant <f32: 1.0> : tile<16x1xf32>
    %143 = select %129, %52, %142 : tile<16x1xi1>, tile<16x1xf32>
    %144 = log2 %143 : tile<16x1xf32>
    %145 = addf %51, %144 rounding<nearest_even> : tile<16x1xf32>
    %146 = constant <f32: -Infinity> : tile<16x1xf32>
    %147 = select %129, %145, %146 : tile<16x1xi1>, tile<16x1xf32>
    %148 = reshape %147 : tile<16x1xf32> -> tile<1x16x1xf32>
    %149 = assume div_by<16>, %arg5 : tile<ptr<f32>>
    %150 = make_tensor_view %149, shape = [128, 8, 1], strides = [8, 1, 1] : tensor_view<128x8x1xf32, strides=[8, 1, 1]>
    %151 = make_partition_view %150 : partition_view<tile=(1x16x1), padding_value = zero, tensor_view<128x8x1xf32, strides=[8, 1, 1]>, dim_map=[0, 1, 2]>
    %152 = store_view_tko weak %148, %151[%6, %9, %13] token=%141 : tile<1x16x1xf32>, partition_view<tile=(1x16x1), padding_value = zero, tensor_view<128x8x1xf32, strides=[8, 1, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> token
    return
  }
}
