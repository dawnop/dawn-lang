cuda_tile.module @m {
  entry @swiglu_f32_large(%arg0: tile<ptr<f32>>, %arg1: tile<ptr<f32>>, %arg2: tile<ptr<f32>>) {
    %0 = make_token : token
    %1 = assume div_by<16>, %arg0 : tile<ptr<f32>>
    %2 = make_tensor_view %1, shape = [4, 11008], strides = [11008, 1] : tensor_view<4x11008xf32, strides=[11008, 1]>
    %3 = make_partition_view %2 : partition_view<tile=(4x128), padding_value = zero, tensor_view<4x11008xf32, strides=[11008, 1]>, dim_map=[0, 1]>
    %4, %5, %6 = get_tile_block_id : tile<i32>
    %7, %8, %9 = get_tile_block_id : tile<i32>
    %10, %11 = load_view_tko weak %3[%4, %8] token=%0 : partition_view<tile=(4x128), padding_value = zero, tensor_view<4x11008xf32, strides=[11008, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<4x128xf32>, token
    %12 = assume div_by<16>, %arg1 : tile<ptr<f32>>
    %13 = make_tensor_view %12, shape = [4, 11008], strides = [11008, 1] : tensor_view<4x11008xf32, strides=[11008, 1]>
    %14 = make_partition_view %13 : partition_view<tile=(4x128), padding_value = zero, tensor_view<4x11008xf32, strides=[11008, 1]>, dim_map=[0, 1]>
    %15, %16 = load_view_tko weak %14[%4, %8] token=%0 : partition_view<tile=(4x128), padding_value = zero, tensor_view<4x11008xf32, strides=[11008, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<4x128xf32>, token
    %17 = negf %10 : tile<4x128xf32>
    %18 = exp %17 : tile<4x128xf32>
    %19 = constant <f32: 1.0> : tile<4x128xf32>
    %20 = addf %19, %18 rounding<nearest_even> : tile<4x128xf32>
    %21 = divf %10, %20 rounding<nearest_even> : tile<4x128xf32>
    %22 = mulf %21, %15 rounding<nearest_even> : tile<4x128xf32>
    %23 = assume div_by<16>, %arg2 : tile<ptr<f32>>
    %24 = make_tensor_view %23, shape = [4, 11008], strides = [11008, 1] : tensor_view<4x11008xf32, strides=[11008, 1]>
    %25 = make_partition_view %24 : partition_view<tile=(4x128), padding_value = zero, tensor_view<4x11008xf32, strides=[11008, 1]>, dim_map=[0, 1]>
    %26 = store_view_tko weak %22, %25[%4, %8] token=%0 : tile<4x128xf32>, partition_view<tile=(4x128), padding_value = zero, tensor_view<4x11008xf32, strides=[11008, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    return
  }
}
