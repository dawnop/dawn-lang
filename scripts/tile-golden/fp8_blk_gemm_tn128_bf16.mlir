cuda_tile.module @m {
  entry @fp8_blk_gemm_tn128_bf16(%arg0: tile<ptr<f8E4M3FN>>, %arg1: tile<ptr<f8E4M3FN>>, %arg2: tile<ptr<f32>>, %arg3: tile<ptr<f32>>, %arg4: tile<ptr<bf16>>) {
    %0 = make_token : token
    %1 = constant <f32: 0.0> : tile<64x128xf32>
    %2 = constant <i32: 0> : tile<i32>
    %3 = constant <i32: 4> : tile<i32>
    %4 = constant <i32: 1> : tile<i32>
    %5 = for %6 in (%2 to %3, step %4) : tile<i32> iter_values(%7 = %1) -> (tile<64x128xf32>) {
      %8 = assume div_by<16>, %arg0 : tile<ptr<f8E4M3FN>>
      %9 = make_tensor_view %8, shape = [256, 512], strides = [512, 1] : tensor_view<256x512xf8E4M3FN, strides=[512, 1]>
      %10 = make_partition_view %9 : partition_view<tile=(64x128), padding_value = zero, tensor_view<256x512xf8E4M3FN, strides=[512, 1]>, dim_map=[0, 1]>
      %11, %12, %13 = get_tile_block_id : tile<i32>
      %14, %15 = load_view_tko weak %10[%11, %6] token=%0 : partition_view<tile=(64x128), padding_value = zero, tensor_view<256x512xf8E4M3FN, strides=[512, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<64x128xf8E4M3FN>, token
      %16 = assume div_by<16>, %arg1 : tile<ptr<f8E4M3FN>>
      %17 = make_tensor_view %16, shape = [512, 256], strides = [256, 1] : tensor_view<512x256xf8E4M3FN, strides=[256, 1]>
      %18 = make_partition_view %17 : partition_view<tile=(128x128), padding_value = zero, tensor_view<512x256xf8E4M3FN, strides=[256, 1]>, dim_map=[0, 1]>
      %19, %20, %21 = get_tile_block_id : tile<i32>
      %22, %23 = load_view_tko weak %18[%6, %20] token=%0 : partition_view<tile=(128x128), padding_value = zero, tensor_view<512x256xf8E4M3FN, strides=[256, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<128x128xf8E4M3FN>, token
      %24 = assume div_by<16>, %arg2 : tile<ptr<f32>>
      %25 = make_tensor_view %24, shape = [256, 4], strides = [4, 1] : tensor_view<256x4xf32, strides=[4, 1]>
      %26 = make_partition_view %25 : partition_view<tile=(64x1), padding_value = zero, tensor_view<256x4xf32, strides=[4, 1]>, dim_map=[0, 1]>
      %27, %28 = load_view_tko weak %26[%11, %6] token=%0 : partition_view<tile=(64x1), padding_value = zero, tensor_view<256x4xf32, strides=[4, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<64x1xf32>, token
      %29 = assume div_by<16>, %arg3 : tile<ptr<f32>>
      %30 = make_tensor_view %29, shape = [4, 2], strides = [2, 1] : tensor_view<4x2xf32, strides=[2, 1]>
      %31 = make_partition_view %30 : partition_view<tile=(1x1), padding_value = zero, tensor_view<4x2xf32, strides=[2, 1]>, dim_map=[0, 1]>
      %32, %33 = load_view_tko weak %31[%6, %20] token=%0 : partition_view<tile=(1x1), padding_value = zero, tensor_view<4x2xf32, strides=[2, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1xf32>, token
      %34 = broadcast %32 : tile<1x1xf32> -> tile<64x1xf32>
      %35 = mulf %27, %34 rounding<nearest_even> : tile<64x1xf32>
      %36 = mmaf %14, %22, %1 : tile<64x128xf8E4M3FN>, tile<128x128xf8E4M3FN>, tile<64x128xf32>
      %37 = broadcast %35 : tile<64x1xf32> -> tile<64x128xf32>
      %38 = fma %36, %37, %7 rounding<nearest_even> : tile<64x128xf32>
      continue %38 : tile<64x128xf32>
    }
    %39 = ftof %5 rounding<nearest_even> : tile<64x128xf32> -> tile<64x128xbf16>
    %40 = assume div_by<16>, %arg4 : tile<ptr<bf16>>
    %41 = make_tensor_view %40, shape = [256, 256], strides = [256, 1] : tensor_view<256x256xbf16, strides=[256, 1]>
    %42 = make_partition_view %41 : partition_view<tile=(64x128), padding_value = zero, tensor_view<256x256xbf16, strides=[256, 1]>, dim_map=[0, 1]>
    %43, %44, %45 = get_tile_block_id : tile<i32>
    %46, %47, %48 = get_tile_block_id : tile<i32>
    %49 = store_view_tko weak %39, %42[%43, %47] token=%0 : tile<64x128xbf16>, partition_view<tile=(64x128), padding_value = zero, tensor_view<256x256xbf16, strides=[256, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    return
  }
}
