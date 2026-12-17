cuda_tile.module @m {
  entry @swiglu_bf16_tail(%arg0: tile<ptr<bf16>>, %arg1: tile<ptr<bf16>>, %arg2: tile<ptr<bf16>>) {
    %0 = make_token : token
    %1 = assume div_by<16>, %arg0 : tile<ptr<bf16>>
    %2 = make_tensor_view %1, shape = [17, 257], strides = [257, 1] : tensor_view<17x257xbf16, strides=[257, 1]>
    %3 = make_partition_view %2 : partition_view<tile=(32x128), padding_value = zero, tensor_view<17x257xbf16, strides=[257, 1]>, dim_map=[0, 1]>
    %4, %5, %6 = get_tile_block_id : tile<i32>
    %7, %8, %9 = get_tile_block_id : tile<i32>
    %10, %11 = load_view_tko weak %3[%4, %8] token=%0 : partition_view<tile=(32x128), padding_value = zero, tensor_view<17x257xbf16, strides=[257, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<32x128xbf16>, token
    %12 = assume div_by<16>, %arg1 : tile<ptr<bf16>>
    %13 = make_tensor_view %12, shape = [17, 257], strides = [257, 1] : tensor_view<17x257xbf16, strides=[257, 1]>
    %14 = make_partition_view %13 : partition_view<tile=(32x128), padding_value = zero, tensor_view<17x257xbf16, strides=[257, 1]>, dim_map=[0, 1]>
    %15, %16 = load_view_tko weak %14[%4, %8] token=%0 : partition_view<tile=(32x128), padding_value = zero, tensor_view<17x257xbf16, strides=[257, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<32x128xbf16>, token
    %17 = ftof %10 rounding<nearest_even> : tile<32x128xbf16> -> tile<32x128xf32>
    %18 = ftof %15 rounding<nearest_even> : tile<32x128xbf16> -> tile<32x128xf32>
    %19 = negf %17 : tile<32x128xf32>
    %20 = exp %19 : tile<32x128xf32>
    %21 = constant <f32: 1.0> : tile<32x128xf32>
    %22 = addf %21, %20 rounding<nearest_even> : tile<32x128xf32>
    %23 = divf %17, %22 rounding<nearest_even> : tile<32x128xf32>
    %24 = mulf %23, %18 rounding<nearest_even> : tile<32x128xf32>
    %25 = ftof %24 rounding<nearest_even> : tile<32x128xf32> -> tile<32x128xbf16>
    %26 = assume div_by<16>, %arg2 : tile<ptr<bf16>>
    %27 = make_tensor_view %26, shape = [17, 257], strides = [257, 1] : tensor_view<17x257xbf16, strides=[257, 1]>
    %28 = make_partition_view %27 : partition_view<tile=(32x128), padding_value = zero, tensor_view<17x257xbf16, strides=[257, 1]>, dim_map=[0, 1]>
    %29 = store_view_tko weak %25, %28[%4, %8] token=%0 : tile<32x128xbf16>, partition_view<tile=(32x128), padding_value = zero, tensor_view<17x257xbf16, strides=[257, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    return
  }
}
