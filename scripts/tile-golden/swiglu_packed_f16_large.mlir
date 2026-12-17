cuda_tile.module @m {
  entry @swiglu_packed_f16_large(%arg0: tile<ptr<f16>>, %arg1: tile<ptr<f16>>) {
    %0 = make_token : token
    %1 = constant <i32: 0> : tile<i32>
    %2 = assume div_by<16>, %arg0 : tile<ptr<f16>>
    %3 = offset %2, %1 : tile<ptr<f16>>, tile<i32> -> tile<ptr<f16>>
    %4 = make_tensor_view %3, shape = [8, 3072], strides = [6144, 1] : tensor_view<8x3072xf16, strides=[6144, 1]>
    %5 = make_partition_view %4 : partition_view<tile=(8x128), padding_value = zero, tensor_view<8x3072xf16, strides=[6144, 1]>, dim_map=[0, 1]>
    %6 = constant <i32: 3072> : tile<i32>
    %7 = assume div_by<16>, %arg0 : tile<ptr<f16>>
    %8 = offset %7, %6 : tile<ptr<f16>>, tile<i32> -> tile<ptr<f16>>
    %9 = make_tensor_view %8, shape = [8, 3072], strides = [6144, 1] : tensor_view<8x3072xf16, strides=[6144, 1]>
    %10 = make_partition_view %9 : partition_view<tile=(8x128), padding_value = zero, tensor_view<8x3072xf16, strides=[6144, 1]>, dim_map=[0, 1]>
    %11, %12, %13 = get_tile_block_id : tile<i32>
    %14, %15, %16 = get_tile_block_id : tile<i32>
    %17, %18 = load_view_tko weak %5[%11, %15] token=%0 : partition_view<tile=(8x128), padding_value = zero, tensor_view<8x3072xf16, strides=[6144, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<8x128xf16>, token
    %19, %20 = load_view_tko weak %10[%11, %15] token=%0 : partition_view<tile=(8x128), padding_value = zero, tensor_view<8x3072xf16, strides=[6144, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<8x128xf16>, token
    %21 = ftof %17 rounding<nearest_even> : tile<8x128xf16> -> tile<8x128xf32>
    %22 = ftof %19 rounding<nearest_even> : tile<8x128xf16> -> tile<8x128xf32>
    %23 = negf %21 : tile<8x128xf32>
    %24 = exp %23 : tile<8x128xf32>
    %25 = constant <f32: 1.0> : tile<8x128xf32>
    %26 = addf %25, %24 rounding<nearest_even> : tile<8x128xf32>
    %27 = divf %21, %26 rounding<nearest_even> : tile<8x128xf32>
    %28 = mulf %27, %22 rounding<nearest_even> : tile<8x128xf32>
    %29 = ftof %28 rounding<nearest_even> : tile<8x128xf32> -> tile<8x128xf16>
    %30 = assume div_by<16>, %arg1 : tile<ptr<f16>>
    %31 = make_tensor_view %30, shape = [8, 3072], strides = [3072, 1] : tensor_view<8x3072xf16, strides=[3072, 1]>
    %32 = make_partition_view %31 : partition_view<tile=(8x128), padding_value = zero, tensor_view<8x3072xf16, strides=[3072, 1]>, dim_map=[0, 1]>
    %33, %34, %35 = get_tile_block_id : tile<i32>
    %36, %37, %38 = get_tile_block_id : tile<i32>
    %39 = store_view_tko weak %29, %32[%33, %37] token=%0 : tile<8x128xf16>, partition_view<tile=(8x128), padding_value = zero, tensor_view<8x3072xf16, strides=[3072, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    return
  }
}
