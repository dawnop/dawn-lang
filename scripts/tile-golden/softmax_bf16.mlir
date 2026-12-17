cuda_tile.module @m {
  entry @softmax_bf16(%arg0: tile<ptr<bf16>>, %arg1: tile<ptr<f32>>) {
    %0 = make_token : token
    %1 = constant <i32: 0> : tile<i32>
    %2 = assume div_by<16>, %arg0 : tile<ptr<bf16>>
    %3 = make_tensor_view %2, shape = [65, 256], strides = [256, 1] : tensor_view<65x256xbf16, strides=[256, 1]>
    %4 = make_partition_view %3 : partition_view<tile=(1x256), padding_value = neg_inf, tensor_view<65x256xbf16, strides=[256, 1]>, dim_map=[0, 1]>
    %5, %6, %7 = get_tile_block_id : tile<i32>
    %8, %9 = load_view_tko weak %4[%5, %1] token=%0 : partition_view<tile=(1x256), padding_value = neg_inf, tensor_view<65x256xbf16, strides=[256, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x256xbf16>, token
    %10 = ftof %8 rounding<nearest_even> : tile<1x256xbf16> -> tile<1x256xf32>
    %11 = reshape %10 : tile<1x256xf32> -> tile<256xf32>
    %12 = reduce %11 dim=0 identities=[-Infinity : f32] : tile<256xf32> -> tile<f32> (%13: tile<f32>, %14: tile<f32>) {
      %15 = maxf %13, %14 : tile<f32>
      yield %15 : tile<f32>
    }
    %16 = reshape %12 : tile<f32> -> tile<1x1xf32>
    %17 = broadcast %16 : tile<1x1xf32> -> tile<1x256xf32>
    %18 = subf %10, %17 rounding<nearest_even> : tile<1x256xf32>
    %19 = exp %18 : tile<1x256xf32>
    %20 = reshape %19 : tile<1x256xf32> -> tile<256xf32>
    %21 = reduce %20 dim=0 identities=[0.0 : f32] : tile<256xf32> -> tile<f32> (%22: tile<f32>, %23: tile<f32>) {
      %24 = addf %22, %23 rounding<nearest_even> : tile<f32>
      yield %24 : tile<f32>
    }
    %25 = reshape %21 : tile<f32> -> tile<1x1xf32>
    %26 = broadcast %25 : tile<1x1xf32> -> tile<1x256xf32>
    %27 = divf %19, %26 rounding<nearest_even> : tile<1x256xf32>
    %28 = assume div_by<16>, %arg1 : tile<ptr<f32>>
    %29 = make_tensor_view %28, shape = [65, 256], strides = [256, 1] : tensor_view<65x256xf32, strides=[256, 1]>
    %30 = make_partition_view %29 : partition_view<tile=(1x256), padding_value = zero, tensor_view<65x256xf32, strides=[256, 1]>, dim_map=[0, 1]>
    %31, %32, %33 = get_tile_block_id : tile<i32>
    %34 = store_view_tko weak %27, %30[%5, %32] token=%0 : tile<1x256xf32>, partition_view<tile=(1x256), padding_value = zero, tensor_view<65x256xf32, strides=[256, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    return
  }
}
