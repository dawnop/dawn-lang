cuda_tile.module @m {
  entry @swiglu_packed_bf16_tail(%arg0: tile<ptr<bf16>>, %arg1: tile<ptr<f32>>) {
    %0 = make_token : token
    %1 = constant <i32: 0> : tile<i32>
    %2 = assume div_by<16>, %arg0 : tile<ptr<bf16>>
    %3 = offset %2, %1 : tile<ptr<bf16>>, tile<i32> -> tile<ptr<bf16>>
    %4 = make_tensor_view %3, shape = [17, 257], strides = [514, 1] : tensor_view<17x257xbf16, strides=[514, 1]>
    %5 = make_partition_view %4 : partition_view<tile=(32x128), padding_value = zero, tensor_view<17x257xbf16, strides=[514, 1]>, dim_map=[0, 1]>
    %6 = constant <i32: 257> : tile<i32>
    %7 = assume div_by<16>, %arg0 : tile<ptr<bf16>>
    %8 = offset %7, %6 : tile<ptr<bf16>>, tile<i32> -> tile<ptr<bf16>>
    %9 = make_tensor_view %8, shape = [17, 257], strides = [514, 1] : tensor_view<17x257xbf16, strides=[514, 1]>
    %10 = make_partition_view %9 : partition_view<tile=(32x128), padding_value = zero, tensor_view<17x257xbf16, strides=[514, 1]>, dim_map=[0, 1]>
    %11, %12, %13 = get_tile_block_id : tile<i32>
    %14, %15, %16 = get_tile_block_id : tile<i32>
    %17, %18 = load_view_tko weak %5[%11, %15] token=%0 : partition_view<tile=(32x128), padding_value = zero, tensor_view<17x257xbf16, strides=[514, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<32x128xbf16>, token
    %19, %20 = load_view_tko weak %10[%11, %15] token=%0 : partition_view<tile=(32x128), padding_value = zero, tensor_view<17x257xbf16, strides=[514, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<32x128xbf16>, token
    %21 = ftof %17 rounding<nearest_even> : tile<32x128xbf16> -> tile<32x128xf32>
    %22 = ftof %19 rounding<nearest_even> : tile<32x128xbf16> -> tile<32x128xf32>
    %23 = negf %21 : tile<32x128xf32>
    %24 = exp %23 : tile<32x128xf32>
    %25 = constant <f32: 1.0> : tile<32x128xf32>
    %26 = addf %25, %24 rounding<nearest_even> : tile<32x128xf32>
    %27 = divf %21, %26 rounding<nearest_even> : tile<32x128xf32>
    %28 = mulf %27, %22 rounding<nearest_even> : tile<32x128xf32>
    %29 = assume div_by<16>, %arg1 : tile<ptr<f32>>
    %30 = make_tensor_view %29, shape = [17, 257], strides = [257, 1] : tensor_view<17x257xf32, strides=[257, 1]>
    %31 = make_partition_view %30 : partition_view<tile=(32x128), padding_value = zero, tensor_view<17x257xf32, strides=[257, 1]>, dim_map=[0, 1]>
    %32, %33, %34 = get_tile_block_id : tile<i32>
    %35, %36, %37 = get_tile_block_id : tile<i32>
    %38 = store_view_tko weak %28, %31[%32, %36] token=%0 : tile<32x128xf32>, partition_view<tile=(32x128), padding_value = zero, tensor_view<17x257xf32, strides=[257, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    return
  }
}
