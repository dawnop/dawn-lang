cuda_tile.module @m {
  entry @swiglu_packed_f32_large(%arg0: tile<ptr<f32>>, %arg1: tile<ptr<f32>>) {
    %0 = make_token : token
    %1 = constant <i32: 0> : tile<i32>
    %2 = assume div_by<16>, %arg0 : tile<ptr<f32>>
    %3 = offset %2, %1 : tile<ptr<f32>>, tile<i32> -> tile<ptr<f32>>
    %4 = make_tensor_view %3, shape = [4, 5120], strides = [10240, 1] : tensor_view<4x5120xf32, strides=[10240, 1]>
    %5 = make_partition_view %4 : partition_view<tile=(4x128), padding_value = zero, tensor_view<4x5120xf32, strides=[10240, 1]>, dim_map=[0, 1]>
    %6 = constant <i32: 5120> : tile<i32>
    %7 = assume div_by<16>, %arg0 : tile<ptr<f32>>
    %8 = offset %7, %6 : tile<ptr<f32>>, tile<i32> -> tile<ptr<f32>>
    %9 = make_tensor_view %8, shape = [4, 5120], strides = [10240, 1] : tensor_view<4x5120xf32, strides=[10240, 1]>
    %10 = make_partition_view %9 : partition_view<tile=(4x128), padding_value = zero, tensor_view<4x5120xf32, strides=[10240, 1]>, dim_map=[0, 1]>
    %11, %12, %13 = get_tile_block_id : tile<i32>
    %14, %15, %16 = get_tile_block_id : tile<i32>
    %17, %18 = load_view_tko weak %5[%11, %15] token=%0 : partition_view<tile=(4x128), padding_value = zero, tensor_view<4x5120xf32, strides=[10240, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<4x128xf32>, token
    %19, %20 = load_view_tko weak %10[%11, %15] token=%0 : partition_view<tile=(4x128), padding_value = zero, tensor_view<4x5120xf32, strides=[10240, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<4x128xf32>, token
    %21 = negf %17 : tile<4x128xf32>
    %22 = exp %21 : tile<4x128xf32>
    %23 = constant <f32: 1.0> : tile<4x128xf32>
    %24 = addf %23, %22 rounding<nearest_even> : tile<4x128xf32>
    %25 = divf %17, %24 rounding<nearest_even> : tile<4x128xf32>
    %26 = mulf %25, %19 rounding<nearest_even> : tile<4x128xf32>
    %27 = assume div_by<16>, %arg1 : tile<ptr<f32>>
    %28 = make_tensor_view %27, shape = [4, 5120], strides = [5120, 1] : tensor_view<4x5120xf32, strides=[5120, 1]>
    %29 = make_partition_view %28 : partition_view<tile=(4x128), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>
    %30, %31, %32 = get_tile_block_id : tile<i32>
    %33, %34, %35 = get_tile_block_id : tile<i32>
    %36 = store_view_tko weak %26, %29[%30, %34] token=%0 : tile<4x128xf32>, partition_view<tile=(4x128), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    return
  }
}
